#include <Wire.h>
#include <math.h>

#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLEUtils.h>
#include <BLE2902.h>

// ------------------- MPU6050 -------------------
const int MPU = 0x68;
const int SDA_PIN = 2;
const int SCL_PIN = 15;

int16_t AcX_raw, AcY_raw, AcZ_raw;

// MPU6050 accel scale: +/-2g => 16384 LSB/g
const float ACC_SCALE = 16384.0f;
const float G = 9.80665f;

// ------------ Filtering / Detection Tuning ------------
/*
  Gravity removal:
  Low-pass the measured accel to estimate gravity vector,
  subtract it to get "linear acceleration" (gravity-free).
*/
float GRAVITY_ALPHA = 0.92f;     // closer to 1.0 = slower gravity tracking

// Deadband on linear accel components (kills tiny movement noise)
float NOISE_THRESHOLD = 0.35f;   // m/s^2

// Make it more punishing by default
float HIT_THRESHOLD   = 14.0f;   // m/s^2 (was 12.0 in previous)
float RESET_THRESHOLD = 4.0f;    // must fall below this to re-arm

// Sampling
const unsigned long SAMPLE_MS = 20; // ~50 Hz

// You asked for 0.1s after each hit => hard debounce/lockout
const unsigned long HIT_DEBOUNCE_MS = 100;

// Extra: if you still get "double hit" behavior, increase this a bit
const unsigned long HIT_COOLDOWN_MS = 200;

// State
float gX = 0, gY = 0, gZ = 0;   // gravity estimate (m/s^2)
float prevLinMag = 0;           // previous linear magnitude (m/s^2)

unsigned long lastSample = 0;
unsigned long lastHitTime = 0;

bool armed = true;              // must drop below RESET_THRESHOLD after a hit

static inline float deadband(float v, float thr) {
  return (fabsf(v) < thr) ? 0.0f : v;
}

// ------------------- BLE UUIDs -------------------
static const char* DEVICE_NAME  = "ESP32_MPU6050_BLE";
static const char* SERVICE_UUID = "6e400001-b5a3-f393-e0a9-e50e24dcca9e";
static const char* CHAR_UUID_TX = "6e400003-b5a3-f393-e0a9-e50e24dcca9e";
static const char* CHAR_UUID_RX = "6e400002-b5a3-f393-e0a9-e50e24dcca9e";

BLECharacteristic* pTxCharacteristic = nullptr;
BLECharacteristic* pRxCharacteristic = nullptr;

volatile bool deviceConnected = false;

class MyServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer* pServer) override {
    deviceConnected = true;
    Serial.println("BLE client connected");
  }
  void onDisconnect(BLEServer* pServer) override {
    deviceConnected = false;
    Serial.println("BLE client disconnected");
    BLEAdvertising* adv = BLEDevice::getAdvertising();
    adv->start();
    Serial.println("BLE advertising restarted");
  }
};

class RxCallbacks : public BLECharacteristicCallbacks {
  void onWrite(BLECharacteristic* pCharacteristic) override {
    String cmd = pCharacteristic->getValue();
    cmd.trim();
    if (cmd.length() == 0) return;

    Serial.print("RX from phone: ");
    Serial.println(cmd);

    if (cmd.equalsIgnoreCase("PING")) {
      if (deviceConnected && pTxCharacteristic) {
        String msg = "PONG";
        pTxCharacteristic->setValue((uint8_t*)msg.c_str(), msg.length());
        pTxCharacteristic->notify();
      }
    }
    else if (cmd.startsWith("THRESH=")) {
      float v = cmd.substring(7).toFloat();
      if (v > 0) {
        HIT_THRESHOLD = v;
        Serial.print("Updated HIT_THRESHOLD = ");
        Serial.println(HIT_THRESHOLD);
      }
    }
    else if (cmd.startsWith("RESET=")) {
      float v = cmd.substring(6).toFloat();
      if (v >= 0) {
        RESET_THRESHOLD = v;
        Serial.print("Updated RESET_THRESHOLD = ");
        Serial.println(RESET_THRESHOLD);
      }
    }
    else if (cmd.startsWith("NOISE=")) {
      float v = cmd.substring(6).toFloat();
      if (v >= 0) {
        NOISE_THRESHOLD = v;
        Serial.print("Updated NOISE_THRESHOLD = ");
        Serial.println(NOISE_THRESHOLD);
      }
    }
    else if (cmd.startsWith("ALPHA=")) {
      float v = cmd.substring(6).toFloat();
      if (v > 0.0f && v < 1.0f) {
        GRAVITY_ALPHA = v;
        Serial.print("Updated GRAVITY_ALPHA = ");
        Serial.println(GRAVITY_ALPHA, 4);
      }
    }
  }
};

void setupBLE() {
  BLEDevice::init(DEVICE_NAME);

  BLEServer* pServer = BLEDevice::createServer();
  pServer->setCallbacks(new MyServerCallbacks());

  BLEService* pService = pServer->createService(SERVICE_UUID);

  pTxCharacteristic = pService->createCharacteristic(
    CHAR_UUID_TX,
    BLECharacteristic::PROPERTY_NOTIFY | BLECharacteristic::PROPERTY_READ
  );
  pTxCharacteristic->addDescriptor(new BLE2902());
  pTxCharacteristic->setValue("READY");

  pRxCharacteristic = pService->createCharacteristic(
    CHAR_UUID_RX,
    BLECharacteristic::PROPERTY_WRITE | BLECharacteristic::PROPERTY_WRITE_NR
  );
  pRxCharacteristic->setCallbacks(new RxCallbacks());

  pService->start();

  BLEAdvertising* pAdvertising = BLEDevice::getAdvertising();
  pAdvertising->addServiceUUID(SERVICE_UUID);
  pAdvertising->setScanResponse(true);

  // iOS friendliness
  pAdvertising->setMinPreferred(0x06);
  pAdvertising->setMinPreferred(0x12);

  pAdvertising->start();

  Serial.print("BLE ready. Advertising as: ");
  Serial.println(DEVICE_NAME);
}

void bleNotifyMessage(const String& msg) {
  if (!deviceConnected || pTxCharacteristic == nullptr) return;
  pTxCharacteristic->setValue((uint8_t*)msg.c_str(), msg.length());
  pTxCharacteristic->notify();
}

// ------------------- MPU6050 helpers -------------------
bool readAccel(float &ax_ms2, float &ay_ms2, float &az_ms2) {
  Wire.beginTransmission(MPU);
  Wire.write(0x3B); // accel start register
  if (Wire.endTransmission(false) != 0) return false;

  Wire.requestFrom(MPU, 6, true);
  if (Wire.available() != 6) return false;

  AcX_raw = (Wire.read() << 8) | Wire.read();
  AcY_raw = (Wire.read() << 8) | Wire.read();
  AcZ_raw = (Wire.read() << 8) | Wire.read();

  ax_ms2 = (AcX_raw / ACC_SCALE) * G;
  ay_ms2 = (AcY_raw / ACC_SCALE) * G;
  az_ms2 = (AcZ_raw / ACC_SCALE) * G;
  return true;
}

// ------------------- Arduino -------------------
void setup() {
  Serial.begin(115200);
  Wire.begin(SDA_PIN, SCL_PIN);

  // Wake MPU-6050
  Wire.beginTransmission(MPU);
  Wire.write(0x6B);
  Wire.write(0);
  Wire.endTransmission(true);

  delay(50);

  // Initialize gravity estimate from first read (prevents startup spike)
  float ax, ay, az;
  if (readAccel(ax, ay, az)) {
    gX = ax; gY = ay; gZ = az;
  }

  Serial.println("MPU6050 ready");
  setupBLE();
}

void loop() {
  unsigned long now = millis();
  if (now - lastSample < SAMPLE_MS) return;
  lastSample = now;

  float ax, ay, az;
  if (!readAccel(ax, ay, az)) return;

  // 1) Gravity estimate (low-pass)
  gX = GRAVITY_ALPHA * gX + (1.0f - GRAVITY_ALPHA) * ax;
  gY = GRAVITY_ALPHA * gY + (1.0f - GRAVITY_ALPHA) * ay;
  gZ = GRAVITY_ALPHA * gZ + (1.0f - GRAVITY_ALPHA) * az;

  // 2) Remove gravity => linear acceleration
  float lx = ax - gX;
  float ly = ay - gY;
  float lz = az - gZ;

  // 3) Deadband small noise
  lx = deadband(lx, NOISE_THRESHOLD);
  ly = deadband(ly, NOISE_THRESHOLD);
  lz = deadband(lz, NOISE_THRESHOLD);

  // 4) Linear magnitude and delta
  float linMag = sqrtf(lx * lx + ly * ly + lz * lz);
  float delta  = fabsf(linMag - prevLinMag);

  // 5) Re-arm: must calm down after a hit
  if (!armed && linMag < RESET_THRESHOLD) {
    armed = true;
  }

  // 6) Hard lockout after a hit (your 0.1s request) + extra cooldown
  bool debounceOver  = (now - lastHitTime) >= HIT_DEBOUNCE_MS;  // 100ms
  bool cooldownOver  = (now - lastHitTime) >= HIT_COOLDOWN_MS;  // extra protection

  // Detection metric: treat a hit as either a high linMag or a sharp delta
  bool hitCandidate = (linMag > HIT_THRESHOLD) || (delta > HIT_THRESHOLD);

  // You said: "so no new hits can be registered" -> enforce debounce AND cooldown
  if (armed && debounceOver && cooldownOver && hitCandidate) {
    String humanLine = "HIT | linMag=" + String(linMag, 2) + " m/s^2"
                       + " | delta=" + String(delta, 2) + " m/s^2";
    Serial.println(humanLine);

    String dataLine = "DATA:" + String(linMag, 2) + "," + String(delta, 2) + "\n";
    bleNotifyMessage(dataLine);

    lastHitTime = now;
    armed = false; // require drop below RESET_THRESHOLD before any next hit
  }

  prevLinMag = linMag;
}
