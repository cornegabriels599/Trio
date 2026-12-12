# Medtrum Pump BLE Simulator

Standalone macOS **training peripheral** for protocol development. It is not a medical device, does not deliver insulin, and contains no `CBCentralManager` code, so it cannot scan for, connect to, or control a real pump.

> **Safety:** Never run pump training near an active production pump. Use a separate
> training iPhone and Trio installation, keep all real pumps powered off and physically
> out of BLE range, and close the production pump app. The simulator refuses to advertise
> until this isolation is explicitly confirmed in its UI.

## Architecture

- `MedtrumSimulatorProtocol`: radio-independent Medtrum framing, CRC-8, request reassembly, response fragmentation, protocol state, command handlers, and heartbeat encoding.
- `MedtrumPumpBLESimulator`: SwiftUI app and `CBPeripheralManager` adapter.
- CoreBluetooth publishes the real primary service and two real characteristics. The write characteristic accepts Medtrum commands and notifies responses; the read characteristic emits Medtrum state heartbeats.
- Writes are reassembled by Medtrum packet index and validated by CRC. Notifications are constrained to Medtrum's 15-byte fragment payload and queued when `updateValue` reports backpressure.
- The simulator accepts Medtrum's serial-derived authorization request but intentionally does not persist credentials. There is no OS BLE bonding requirement in the driver protocol.

## Protocol coverage

Verified against the packet encoders/parsers in this checkout's `MedtrumKit`:

- discovery and GATT UUIDs
- authorization → synchronize → subscribe connection sequence
- idle/prime/primed/activate onboarding states
- full state sync: patch state, basal, reservoir, activation time, battery, storage/patch ID, alarm flags, and age
- set/get time and set time zone
- scheduled basal profile and absolute temporary basal set/cancel
- bolus start, progress, completion, and cancel
- suspend and resume
- stop/deactivate patch
- patch settings acknowledgement
- low battery/reservoir/expiry warning flags and terminal fault-state injection

Not implemented:

- opcode 99 history-record transfer (Trio's normal sync path in this checkout does not request it)
- extended/combi bolus and relative temp basal
- CGM/auto-mode fields
- real-pump credential rejection, firmware quirks, motor timing, acoustic behavior, or physical fault recovery

The simulator therefore supports the Trio workflows listed above, but it is not a byte-for-byte model of every Medtrum firmware feature. Radio compatibility still needs an on-device iPhone test; protocol tests cannot prove macOS/iPhone RF behavior.

## macOS advertisement limitation

`CBPeripheralManager.startAdvertising(_:)` supports `CBAdvertisementDataLocalNameKey` and
`CBAdvertisementDataServiceUUIDsKey` for app-supplied advertisements. It does not expose
a manufacturer-data input key on macOS. Stock MedtrumKit requires local name `MT` plus an
eight-byte manufacturer payload containing the pump serial, device type, and version.

Consequently, **stock Trio cannot discover or select this Mac peripheral**. The simulator
uses the explicit local name `MT-SIM` and the authentic Medtrum service UUID for protocol
development, but there is intentionally no Trio/MedtrumKit compatibility bypass.

End-to-end stock-driver training requires a dedicated BLE peripheral such as an ESP32 or
nRF52 that can advertise both `MT` and the complete manufacturer payload. Do not change
the app driver to work around the macOS limitation.

Available identities:

- 200U training identity: enter serial `4A12D828` in Trio
- 300U training identity: enter serial `52DF1614` in Trio

## Build and test

The package requires macOS 14 or later.

```sh
cd Simulators/MedtrumPumpBLESimulator
swift build
swift test
swift run MedtrumProtocolChecks
```

Create a local signed `.app` bundle:

```sh
zsh Scripts/build-app.sh
open "../Apps/Medtrum Pump Simulator.app"
```

The script uses an ad-hoc hardened-runtime signature by default and copies the
bundle to the visible `Simulators/Apps` directory. For an Apple Development
signature:

```sh
SIGN_IDENTITY="Apple Development: Your Name (TEAMID)" zsh Scripts/build-app.sh
```

The app bundle includes `NSBluetoothAlwaysUsageDescription`. On first launch, allow Bluetooth access in macOS Privacy & Security.

## Safe protocol development

1. Use a separate training iPhone and separate Trio installation.
2. Keep all real Medtrum pumps powered off and physically out of BLE range.
3. Close the production pump app.
4. Launch **Medtrum Pump Simulator** on a Bluetooth-capable Mac.
5. Read and confirm the isolation checklist before **Start** becomes available.
6. Use a custom protocol test client if needed; stock Trio will not select the Mac peripheral.
7. Press **Stop** when finished. Confirmation is cleared each time advertising stops.

Do not use this software to validate dosing safety, real pump behavior, or clinical decisions.
