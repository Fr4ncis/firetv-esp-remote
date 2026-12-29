// BLE HID remote for a Fire TV, driven by text lines on the USB serial port.
//
//   UP | DOWN | SELECT | HOME ... [hold_ms]   press a named key
//   K <hex usage> [hold_ms]                   raw keyboard usage (page 0x07)
//   C <hex usage> [hold_ms]                   raw consumer usage (page 0x0C)
//   STATUS                                    connection and bond count
//   UNPAIR                                    forget every bonded host
// Each line is answered with "OK ..." or "ERR ...".

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <NimBLEHIDDevice.h>

// Identity copied from the genuine remote as the Fire TV reports it
// (/proc/bus/input/devices: Bus=0005 Vendor=0171 Product=042f Version=007c).
#ifndef DEVICE_NAME
#define DEVICE_NAME "Amazon Fire TV Remote"
#endif
static const uint16_t VENDOR_ID = 0x0171;  // Amazon, a Bluetooth SIG company id
static const uint16_t PRODUCT_ID = 0x042f;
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

static const Key KEYS[] = {
    {"UP", 'K', 0x52},     {"DOWN", 'K', 0x51},    {"LEFT", 'K', 0x50},
    {"RIGHT", 'K', 0x4F},  {"SELECT", 'K', 0x28},  {"BACK", 'C', 0x224},
    {"HOME", 'C', 0x223},  {"MENU", 'C', 0x40},    {"PLAY", 'C', 0xCD},
    {"REW", 'C', 0xB4},    {"FF", 'C', 0xB3},      {"VOLUP", 'C', 0xE9},
    {"VOLDOWN", 'C', 0xEA}, {"MUTE", 'C', 0xE2},   {"POWER", 'C', 0x30},
};

static NimBLECharacteristic *keyboard;
static NimBLECharacteristic *consumer;
static volatile bool connected = false;

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer *, NimBLEConnInfo &) override { connected = true; }
  void onDisconnect(NimBLEServer *, NimBLEConnInfo &, int) override {
    connected = false;
    NimBLEDevice::startAdvertising();
  }
};

static void report(char page, uint16_t usage) {
  if (page == 'K') {
    uint8_t r[8] = {0, 0, (uint8_t)usage, 0, 0, 0, 0, 0};
    keyboard->setValue(r, sizeof(r));
    keyboard->notify();
  } else {
    uint8_t r[2] = {(uint8_t)(usage & 0xFF), (uint8_t)(usage >> 8)};
    consumer->setValue(r, sizeof(r));
    consumer->notify();
  }
}

static const char *press(char page, uint16_t usage, long holdMs) {
  if (!connected) return "ERR not connected";
  if (holdMs <= 0) holdMs = 80;
  if (holdMs > 15000) return "ERR hold over 15000 ms";
  report(page, usage);
  // shortcut: blocks the serial loop for the hold; queue presses if you need them overlapping
  delay(holdMs);
  report(page, 0);
  delay(20);
  return "OK";
}

static void handle(char *line) {
  char *cmd = strtok(line, " \t\r");
  if (!cmd) return;
  for (char *p = cmd; *p; p++) *p = toupper(*p);
  char *a1 = strtok(nullptr, " \t\r");
  char *a2 = strtok(nullptr, " \t\r");

  if (!strcmp(cmd, "STATUS")) {
    Serial.printf("OK connected=%d bonds=%d name=%s\n", connected,
                  NimBLEDevice::getNumBonds(), DEVICE_NAME);
  } else if (!strcmp(cmd, "UNPAIR")) {
    NimBLEDevice::deleteAllBonds();
    for (uint16_t h : NimBLEDevice::getServer()->getPeerDevices())
      NimBLEDevice::getServer()->disconnect(h);
    NimBLEDevice::startAdvertising();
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
  hid->setPnp(0x01, VENDOR_ID, PRODUCT_ID, VERSION);  // 0x01: id assigned by the Bluetooth SIG
  hid->setHidInfo(0x00, 0x01);
  hid->setReportMap((uint8_t *)REPORT_MAP, sizeof(REPORT_MAP));
  hid->setBatteryLevel(100);
  hid->startServices();

  NimBLEAdvertising *adv = NimBLEDevice::getAdvertising();
  adv->setAppearance(0x0180);  // generic remote control
  adv->addServiceUUID(hid->getHidService()->getUUID());
  adv->setName(DEVICE_NAME);
  adv->enableScanResponse(true);
  adv->start();
}

void loop() {
  static char line[64];
  static size_t len = 0;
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
