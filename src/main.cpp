// BLE HID remote for a Fire TV, driven by text lines on the USB serial port.
//
//   UP | DOWN | SELECT | HOME ... [hold_ms]   press a named key
//   K <hex usage> [hold_ms]                   raw keyboard usage (page 0x07)
//   C <hex usage> [hold_ms]                   raw consumer usage (page 0x0C)
//   TEXT <text>                               type printable ASCII, US layout
//   STATUS                                    connection, advertising, pairing and selected device
//   ADVERTISE                                 start advertising again (no-op while connected)
//   REBOOT                                    restart the board; pairings are kept
//
// Several Fire TVs can stay paired and linked; keys go to the selected one only.
//   LIST                                      one "DEV <address> <connected|selected|idle> <name>"
//                                             line per paired Fire TV; all idle while pairing
//   PAIR                                      accept one new Fire TV for 60 s and select it
//                                             (FORGET it first if it is still listed)
//   USE <address>                             switch to a paired Fire TV
//   USE NONE                                  select no Fire TV, which stops connecting
//   NAME <address> <name>                     rename a paired Fire TV
//   FORGET <address>                          unpair one Fire TV
//   UNPAIR                                    unpair them all
// Each command ends with one "OK ..." or "ERR ..." line.

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>
#include <Preferences.h>

// Identity copied from the genuine remote as the Fire TV reports it
// (/proc/bus/input/devices: Bus=0005 Vendor=0171 Product=042f Version=007c).
#ifndef DEVICE_NAME
#define DEVICE_NAME "Amazon Fire TV Remote"
#endif
static const uint16_t VENDOR_ID = 0x0171;  // Amazon, a Bluetooth SIG company id
static const uint16_t PRODUCT_ID = 0x042f;
// The vendor reported once connected: Amazon's Lab126, a USB id. Fire OS recognizes a remote by the
// product id alone, but picks the key layout by both: the one for 0171:042f has no letters or
// digits, and for 1949:042f it falls back to its generic one, which has them and the remote's keys.
static const uint16_t HID_VENDOR_ID = 0x1949;
static const uint16_t VERSION = 0x007c;

static const uint8_t REPORT_MAP[] = {
    // Report 1: keyboard, 8 modifier bits + reserved byte + 6 key slots
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x01,
    0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01,
    0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
    0x75, 0x08, 0x95, 0x01, 0x81, 0x01,
    0x05, 0x07, 0x19, 0x00, 0x29, 0xFF, 0x15, 0x00, 0x26, 0xFF, 0x00,
    0x75, 0x08, 0x95, 0x06, 0x81, 0x00,
    0xC0,
    // Report 2: consumer control, one 16-bit usage
    0x05, 0x0C, 0x09, 0x01, 0xA1, 0x01, 0x85, 0x02,
    0x15, 0x00, 0x26, 0xFF, 0x03, 0x19, 0x00, 0x2A, 0xFF, 0x03,
    0x75, 0x10, 0x95, 0x01, 0x81, 0x00,
    0xC0,
};

struct Key {
  const char *name;
  char page;  // 'K' keyboard, 'C' consumer
  uint16_t usage;
};

// SELECT is keypad Enter: Fire OS's key layout for this remote model maps nothing else to it.
static const Key KEYS[] = {
    {"UP", 'K', 0x52},     {"DOWN", 'K', 0x51},    {"LEFT", 'K', 0x50},
    {"RIGHT", 'K', 0x4F},  {"SELECT", 'K', 0x58},  {"BACK", 'C', 0x224},
    {"HOME", 'C', 0x223},  {"MENU", 'C', 0x40},    {"PLAY", 'C', 0xCD},
    {"REW", 'C', 0xB4},    {"FF", 'C', 0xB3},      {"VOLUP", 'C', 0xE9},
    {"VOLDOWN", 'C', 0xEA}, {"MUTE", 'C', 0xE2},   {"POWER", 'C', 0x30},
};

static NimBLECharacteristic *keyboard;
static NimBLECharacteristic *consumer;
static Preferences prefs;  // "target", plus a display name per paired address

static const int MAX_DEVICES = MYNEWT_VAL(BLE_STORE_MAX_BONDS);
static const uint32_t PAIRING_MS = 60000;

static NimBLEAddress target;  // the selected Fire TV; null when none is
static bool pairing = false;
static uint32_t pairingEnds = 0;
// Set by the Bluetooth callbacks, acted on in loop().
static volatile bool connected = false;  // encrypted link to the selected Fire TV
static volatile uint16_t connHandle = BLE_HS_CONN_HANDLE_NONE;
static volatile uint16_t newcomer = BLE_HS_CONN_HANDLE_NONE;  // the link that is pairing
static volatile bool needAdvertise = false;
static volatile bool needName = false;
static volatile bool checkLinks = false;  // a link came up whose encryption loop() has yet to check
static volatile uint32_t linkSince = 0;   // when the latest link came up

static String nameKey(const NimBLEAddress &a) {
  String key = a.toString().c_str();
  key.replace(":", "");
  return key;
}

static void setTarget(const NimBLEAddress &a) {
  target = a;
  prefs.putString("target", a.isNull() ? "" : a.toString().c_str());
}

static bool findBond(const char *text, NimBLEAddress &out) {
  for (int i = 0; text && i < NimBLEDevice::getNumBonds(); i++) {
    NimBLEAddress a = NimBLEDevice::getBondedAddress(i);
    if (!strcasecmp(a.toString().c_str(), text)) {
      out = a;
      return true;
    }
  }
  return false;
}

// Finds the selected Fire TV among the links; keys can flow once it is there and encrypted.
static void findTarget() {
  NimBLEServer *server = NimBLEDevice::getServer();
  bool found = false;
  for (uint16_t handle : server->getPeerDevices()) {
    NimBLEConnInfo info = server->getPeerInfoByHandle(handle);
    if (target.isNull() || !(info.getIdAddress() == target) || !info.isEncrypted()) continue;
    connHandle = handle;
    found = true;
  }
  connected = found;
}

// Advertise until the selected Fire TV is linked, or to newcomers while pairing. With nothing
// selected the remote stays silent. Not directed at the selected Fire TV: a Vega stick ignores
// directed advertising after it restarts.
static bool advertise() {
  NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
  adv->stop();
  findTarget();  // again on loop()'s side, in case a callback raced the last one
  if (!pairing && (target.isNull() || connected)) return false;
  NimBLEServer *server = NimBLEDevice::getServer();
  std::vector<uint16_t> links = server->getPeerDevices();
  if (links.size() >= NIMBLE_MAX_CONNECTIONS) {  // free a link; its onDisconnect advertises
    for (uint16_t handle : links)
      if (!(server->getPeerInfoByHandle(handle).getIdAddress() == target)) return server->disconnect(handle);
  }
  bool ok = adv->start();
  Serial.printf("# advertise pairing=%d ok=%d\n", pairing, ok);
  return ok;
}

static void dropLinks() {
  NimBLEServer *server = NimBLEDevice::getServer();
  for (uint16_t handle : server->getPeerDevices()) server->disconnect(handle);
}

class ServerCallbacks : public NimBLEServerCallbacks {
  // Every paired Fire TV may link, selected or not: a Vega stick that is refused for about a
  // minute stops looking for its remote until it is restarted.
  // shortcut: keeps one of NimBLE's 3 links free, so with three Fire TVs on, pairing a fourth or
  // waiting for one that is off still refuses one of them; raise the limit if that comes up
  void onConnect(NimBLEServer *server, NimBLEConnInfo &info) override {
    NimBLEAddress peer = info.getIdAddress();
    bool paired = NimBLEDevice::isBonded(peer);
    bool wanted = peer == target || (paired ? server->getConnectedCount() < NIMBLE_MAX_CONNECTIONS
                                            : pairing && newcomer == BLE_HS_CONN_HANDLE_NONE);
    Serial.printf("# connect id=%s/%d paired=%d wanted=%d\n", peer.toString().c_str(), peer.getType(), paired, wanted);
    if (!wanted) {
      server->disconnect(info);
      return;
    }
    linkSince = millis();
    checkLinks = true;
    if (!paired)
      newcomer = info.getConnHandle();
    else if (!(peer == target) || pairing)
      needAdvertise = true;  // connecting ended it, and the one waited for is still to come
  }
  void onAuthenticationComplete(NimBLEConnInfo &info) override {
    Serial.printf("# auth enc=%d bonded=%d id=%s/%d\n", info.isEncrypted(), info.isBonded(), info.getIdAddress().toString().c_str(), info.getIdAddress().getType());
    if (!info.isEncrypted()) {
      NimBLEDevice::getServer()->disconnect(info);
      return;
    }
    if (info.getConnHandle() == newcomer && info.isBonded()) {
      newcomer = BLE_HS_CONN_HANDLE_NONE;
      pairing = false;
      setTarget(info.getIdAddress());
    }
    findTarget();
    needName = connected;
    needAdvertise = true;  // which stops once the selected Fire TV is linked
  }
  void onDisconnect(NimBLEServer *, NimBLEConnInfo &info, int reason) override {
    Serial.printf("# disconnect id=%s reason=0x%x\n", info.getIdAddress().toString().c_str(), reason);
    if (info.getConnHandle() == newcomer) newcomer = BLE_HS_CONN_HANDLE_NONE;
    findTarget();
    needAdvertise = true;
  }
};

// Line breaks and other control characters would break the one-line-per-device protocol.
static String cleanName(const char *raw) {
  String name = raw;
  for (size_t i = 0; i < name.length(); i++)
    if ((uint8_t)name[i] < 0x20) name.setCharAt(i, ' ');
  name.trim();
  return name.substring(0, 32);
}

// A newly paired Fire TV is listed under its own Bluetooth name until the user renames it.
static void learnName() {
  String key = nameKey(target);
  if (prefs.isKey(key.c_str())) return;
  NimBLEClient *client = NimBLEDevice::getServer()->getClient(connHandle);
  if (!client) return;  // the link just dropped
  NimBLEAttValue value = client->getValue(NimBLEUUID((uint16_t)0x1800), NimBLEUUID((uint16_t)0x2A00));
  String name = cleanName(std::string(value.c_str(), value.length()).c_str());
  if (name.length()) prefs.putString(key.c_str(), name);
}

static void report(char page, uint16_t usage, uint8_t modifiers = 0) {
  if (page == 'K') {
    uint8_t r[8] = {modifiers, 0, (uint8_t)usage, 0, 0, 0, 0, 0};
    keyboard->setValue(r, sizeof(r));
    keyboard->notify(r, sizeof(r), connHandle);
  } else {
    uint8_t r[2] = {(uint8_t)(usage & 0xFF), (uint8_t)(usage >> 8)};
    consumer->setValue(r, sizeof(r));
    consumer->notify(r, sizeof(r), connHandle);
  }
}

static const char *press(char page, uint16_t usage, long holdMs) {
  if (pairing || !connected) return "ERR not connected";
  if (holdMs <= 0) holdMs = 80;
  if (holdMs > 15000) return "ERR hold over 15000 ms";
  report(page, usage);
  // shortcut: blocks the serial loop for the hold; queue presses if you need them overlapping
  delay(holdMs);
  report(page, 0);
  delay(20);
  return "OK";
}

// Keyboard usages 0x04 upwards in order, without and with Shift; \x01 marks a slot with no character.
// shortcut: US layout only, add a table per layout if the Fire TV is ever set to another one
static const char PLAIN[] = "abcdefghijklmnopqrstuvwxyz1234567890\x01\x01\x01\x01 -=[]\\\x01;'`,./";
static const char SHIFTED[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()\x01\x01\x01\x01\x01_+{}|\x01:\"~<>?";

// Returns the usage for an ASCII character (0 if it has none) and whether it needs Shift.
static uint8_t usageFor(char c, bool &shift) {
  if (c < 0x20 || c > 0x7E) return 0;
  const char *p = strchr(PLAIN, c);
  shift = !p;
  if (!p) p = strchr(SHIFTED, c);
  return p ? 0x04 + (p - (shift ? SHIFTED : PLAIN)) : 0;
}

static const char *type(const char *text) {
  if (!text || !*text) return "ERR no text";
  bool shift;
  for (const char *c = text; *c; c++)
    if (!usageFor(*c, shift)) return "ERR unsupported character";
  if (pairing || !connected) return "ERR not connected";
  for (const char *c = text; *c; c++) {
    uint8_t usage = usageFor(*c, shift);
    report('K', usage, shift ? 0x02 : 0);  // 0x02: left Shift
    delay(25);
    report('K', 0);
    delay(25);
  }
  return "OK";
}

// Diagnostic: what nearby remotes advertise. Directed advertising aimed at another host is not
// reported by the controller, so a remote that reconnects without showing up here uses that.
class ScanCallbacks : public NimBLEScanCallbacks {
  void onResult(const NimBLEAdvertisedDevice *d) override {
    Serial.printf("# adv %s/%d type=%d rssi=%d name=%s data=", d->getAddress().toString().c_str(),
                  d->getAddress().getType(), d->getAdvType(), d->getRSSI(), d->getName().c_str());
    for (uint8_t b : d->getPayload()) Serial.printf("%02x", b);
    Serial.println();
  }
};

static void handle(char *line) {
  char *cmd = strtok(line, " \t\r");
  if (!cmd) return;
  for (char *p = cmd; *p; p++) *p = toupper(*p);
  if (!strcmp(cmd, "TEXT")) {
    Serial.println(type(strtok(nullptr, "\r")));  // the rest of the line, spaces kept
    return;
  }
  char *a1 = strtok(nullptr, " \t\r");
  char *a2 = strtok(nullptr, "\r");  // the rest of the line
  NimBLEAddress addr{};  // {}: the default constructor leaves it uninitialized

  if (!strcmp(cmd, "STATUS")) {
    Serial.printf("OK connected=%d advertising=%d pairing=%d bonds=%d/%d target=%s name=%s\n", connected && !pairing,
                  NimBLEDevice::getAdvertising()->isAdvertising(), pairing, NimBLEDevice::getNumBonds(),
                  MAX_DEVICES, target.isNull() ? "none" : target.toString().c_str(), DEVICE_NAME);
  } else if (!strcmp(cmd, "ADVERTISE")) {
    if (connected && !pairing)
      Serial.println("OK already connected");
    else if (!pairing && target.isNull())
      Serial.println("ERR no Fire TV selected");
    else
      Serial.println(advertise() ? "OK advertising" : "ERR advertising failed");
  } else if (!strcmp(cmd, "PROBE")) {  // dump what the connected Fire TV exposes over GATT
    if (!connected) {
      Serial.println("ERR not connected");
      return;
    }
    NimBLEClient *client = NimBLEDevice::getServer()->getClient(connHandle);
    int n = 0;
    for (NimBLERemoteService *svc : client->getServices(true))
      for (NimBLERemoteCharacteristic *chr : svc->getCharacteristics(true)) {
        Serial.printf("GATT %s %s", svc->getUUID().toString().c_str(), chr->getUUID().toString().c_str());
        if (chr->canRead()) {
          NimBLEAttValue v = chr->readValue();
          Serial.print(" =");
          for (size_t i = 0; i < v.length(); i++) Serial.printf(" %02x", v.data()[i]);
          Serial.print(" |");
          for (size_t i = 0; i < v.length(); i++) Serial.print(isprint(v.data()[i]) ? (char)v.data()[i] : '.');
        }
        Serial.println();
        n++;
      }
    Serial.printf("OK %d characteristics\n", n);
  } else if (!strcmp(cmd, "LIST")) {
    int n = NimBLEDevice::getNumBonds();
    for (int i = 0; i < n; i++) {
      NimBLEAddress a = NimBLEDevice::getBondedAddress(i);
      const char *state = pairing || !(a == target) ? "idle" : connected ? "connected" : "selected";
      Serial.printf("DEV %s %s %s\n", a.toString().c_str(), state,
                    prefs.getString(nameKey(a).c_str(), "").c_str());
    }
    Serial.printf("OK %d of %d devices pairing=%d\n", n, MAX_DEVICES, pairing);
  } else if (!strcmp(cmd, "PAIR")) {
    if (NimBLEDevice::getNumBonds() >= MAX_DEVICES) {
      // One more would silently evict the oldest pairing.
      Serial.printf("ERR %d Fire TVs paired already, forget one first\n", MAX_DEVICES);
      return;
    }
    pairing = true;
    pairingEnds = millis() + PAIRING_MS;
    needAdvertise = true;
    Serial.printf("OK pairing for %lu s\n", (unsigned long)(PAIRING_MS / 1000));
  } else if (!strcmp(cmd, "USE")) {
    bool none = a1 && !strcasecmp(a1, "NONE");  // leaves addr null
    if (!none && !findBond(a1, addr)) {
      Serial.println("ERR not a paired address");
      return;
    }
    pairing = false;
    if (newcomer != BLE_HS_CONN_HANDLE_NONE) {  // or it would take over the selection once bonded
      uint16_t handle = newcomer;
      newcomer = BLE_HS_CONN_HANDLE_NONE;
      NimBLEDevice::getServer()->disconnect(handle);
    }
    if (!(addr == target)) setTarget(addr);
    findTarget();
    needAdvertise = true;
    Serial.println("OK");
  } else if (!strcmp(cmd, "REBOOT")) {
    Serial.println("OK");
    Serial.flush();
    delay(50);
    ESP.restart();
  } else if (!strcmp(cmd, "SCAN")) {
    static ScanCallbacks scanCallbacks;
    NimBLEScan *scan = NimBLEDevice::getScan();
    scan->setScanCallbacks(&scanCallbacks, false);
    scan->setActiveScan(true);
    scan->start(a1 ? atol(a1) * 1000 : 10000);
    Serial.println("OK scanning");
  } else if (!strcmp(cmd, "NAME")) {
    String name = cleanName(a2 ? a2 : "");
    if (!findBond(a1, addr))
      Serial.println("ERR not a paired address");
    else if (!name.length())
      Serial.println("ERR no name");
    else {
      prefs.putString(nameKey(addr).c_str(), name);
      Serial.println("OK");
    }
  } else if (!strcmp(cmd, "FORGET")) {
    if (!findBond(a1, addr)) {
      Serial.println("ERR not a paired address");
      return;
    }
    // Fire OS shares a privacy key, and such a pairing cannot be erased while advertising.
    NimBLEDevice::getAdvertising()->stop();
    needAdvertise = true;
    if (!NimBLEDevice::deleteBond(addr)) {  // also ends its link
      Serial.println("ERR could not forget it, try again");
      return;
    }
    if (addr == target) {
      setTarget(NimBLEAddress());
      findTarget();
    }
    prefs.remove(nameKey(addr).c_str());
    Serial.println("OK");
  } else if (!strcmp(cmd, "UNPAIR")) {
    pairing = false;
    prefs.clear();
    setTarget(NimBLEAddress());
    dropLinks();
    NimBLEDevice::deleteAllBonds();
    needAdvertise = true;
    Serial.println("OK");
  } else if ((!strcmp(cmd, "K") || !strcmp(cmd, "C")) && a1) {
    char *end;
    long usage = strtol(a1, &end, 16);
    if (*end || usage < 0 || usage > (cmd[0] == 'K' ? 0xFF : 0x3FF))
      Serial.println("ERR bad usage");
    else
      Serial.println(press(cmd[0], usage, a2 ? atol(a2) : 0));
  } else {
    for (const Key &k : KEYS)
      if (!strcmp(cmd, k.name)) {
        Serial.println(press(k.page, k.usage, a1 ? atol(a1) : 0));
        return;
      }
    Serial.println("ERR unknown command");
  }
}

void setup() {
  Serial.begin(115200);

  NimBLEDevice::init(DEVICE_NAME);
  NimBLEDevice::setSecurityAuth(true, false, true);  // bond, no MITM ("just works"), secure connections
  NimBLEServer *server = NimBLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  NimBLEHIDDevice *hid = new NimBLEHIDDevice(server);
  keyboard = hid->getInputReport(1);
  consumer = hid->getInputReport(2);
  hid->setManufacturer("Amazon");
  hid->setPnp(0x02, HID_VENDOR_ID, PRODUCT_ID, VERSION);  // 0x02: id assigned by the USB forum
  hid->setHidInfo(0x00, 0x01);
  hid->setReportMap((uint8_t *)REPORT_MAP, sizeof(REPORT_MAP));
  hid->setBatteryLevel(100);
  hid->startServices();

  NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
  adv->setAppearance(0x0180);  // generic remote control
  adv->addServiceUUID(hid->getHidService()->getUUID());
  adv->setName(DEVICE_NAME);
  // Fire OS admits a remote to "Add New Remote" by this field, not by name: Amazon's company id,
  // then the product id high byte first (read from its libbluetooth, btif_dm_search_devices_evt).
  adv->setManufacturerData(std::vector<uint8_t>{VENDOR_ID & 0xFF, VENDOR_ID >> 8, PRODUCT_ID >> 8, PRODUCT_ID & 0xFF});
  adv->enableScanResponse(true);

  prefs.begin("remote");
  NimBLEAddress saved;
  if (findBond(prefs.getString("target", "").c_str(), saved))
    target = saved;
  else if (!prefs.isKey("target") && NimBLEDevice::getNumBonds())
    setTarget(NimBLEDevice::getBondedAddress(0));  // paired by firmware that had no selection yet
  advertise();
}

void loop() {
  static char line[256];
  static size_t len = 0;
  if (pairing && (int32_t)(millis() - pairingEnds) > 0) {
    pairing = false;
    needAdvertise = true;
  }
  // A host that connects but never encrypts (it lost its side of the pairing, say) would hold the
  // link, and with it advertising, hostage.
  if (checkLinks && (int32_t)(millis() - linkSince) > 10000) {
    checkLinks = false;
    NimBLEServer *server = NimBLEDevice::getServer();
    for (uint16_t handle : server->getPeerDevices())
      if (!server->getPeerInfoByHandle(handle).isEncrypted()) server->disconnect(handle);
  }
  if (needAdvertise) {
    needAdvertise = false;
    advertise();
  }
  if (needName && connected) {
    needName = false;
    learnName();
  }
  while (Serial.available()) {
    char c = Serial.read();
    if (c == '\n') {
      line[len] = 0;
      len = 0;
      handle(line);
    } else if (len < sizeof(line) - 1) {
      line[len++] = c;
    }
  }
  delay(5);
}
