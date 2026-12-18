# Focus light the app could control

Researched 2026-12-18. Nothing bought or built yet.

The idea: a continuous light that is on while framing and focusing, and off for the exposure. The app would turn it off just before the half-press and back on after the capture signal. Our shots are long exposures (15" and longer), so the light is purely a focus aid; it contributes nothing to the picture.

## Option 1: a light with its own USB control (recommended)

**Logitech Litra Glow or Litra Beam.**

- Powered and controlled over the same USB-C cable: on/off, brightness, colour temperature.
- The USB HID protocol is well understood. Several open-source controllers exist; the most mature is Tim Rogers' `litra` (Rust; `brew tap timrogers/tap && brew install litra`), which works on macOS. Others: `litra-glow` and `litra-controller` (Node, node-hid), an Alfred workflow (Python + hidapitester), and Linux-only Python and Go drivers.
- The app could send the same HID reports itself through IOKit, with no helper program, much as it already reads the Sony devices on USB.
- Only a USB connection can be controlled; Bluetooth-connected Beam units cannot.
- It is a flat panel on a mount, not a lens-mounted ring: an off-camera focus light on a small stand or arm.
- Brightness control means it could also stay on at a set level during an exposure, if that is ever wanted.

## Option 2: any USB lamp, switched by cutting power to its hub port

Use a USB hub that can really switch power on each port, driven by `uhubctl`.

- uhubctl supports macOS: `brew install uhubctl` (or `sudo port install uhubctl`). On macOS 26 and later it needs libusb 1.0.30 or newer.
- On/off only, no brightness. Works with any USB-powered lamp.
- Very few hubs really switch per-port power. Some cut the data lines but leave power on, so test with the lamp itself (it should go dark) before relying on a hub.
- A USB 3 hub on a USB 3 port shows up as two virtual hubs (USB 2 and USB 3), and both must be switched; uhubctl does this automatically unless given `-e`.

USB 3 hubs on uhubctl's compatibility list (from 2018 on, none marked end-of-life). The list does not say which are still sold:

| Vendor / model | Ports | USB | Note from the uhubctl README |
|---|---|---|---|
| Plugable USBC-HUB7BC | 7 | 3.0 | works on 6 of 7 ports, not the rightmost |
| StarTech HB31C3A1CPD3 | 5 | 3.1 | see README note (issue 656) |
| StarTech HB31C2A2CB | 5 | 3.0 | see README note (issue 601) |
| AmazonBasics HU9003V1EBL / HUC9003V1EBL | 7 | 3.1 | |
| AmazonBasics HU9002V1* / HUC9002V1* | 10 | 3.1 | see README note |
| Rosonway RSH-A37S | 7 | 3.0 | |
| Rosonway RSH-ST07C | 7 | 3.0 | only 4 ports work |
| Rosonway RSH-ST10C-6 | 10 | 3.1 | see README note |
| Rosonway RSH-A13 | 13 | 3.1 | see README warning |
| Satechi Mac Mini Hub (M1/M2) | 4 | 3.0 | |
| Lenovo ThinkPad Ultra Dock 40AJ0135EU | 7 | 3.1 | |
| VirtualHere USB3 4-port hub | 4 | 3.0 | 2024; see README note |

### USB lamps for macro

Lens-mounted USB ring lights are scarce:

- **Venus Laowa Front LED Ring Light**: made for the Laowa 25mm f/2.8 2.5–5X Ultra-Macro, clips onto the front of that lens, powered by micro-USB from a separate power bank. Buyers report it gets hot and does not always stay on the lens.
- Most lens-mounted macro ring lights run on batteries, so the app could not control them: **Godox Ring72** (4× AA), **Opteka RL-12** (4× AAA).
- USB ring lights for video calls (Razer and others) mount on a stand, not the lens.

## Not USB, but easy to control

A Wi-Fi light with a local HTTP API, such as the **Elgato Key Light**, runs from mains power and is simple to control from the app over the network.

## Sources

- [timrogers/litra](https://docs.rs/crate/litra/latest)
- [timrogers/litra-glow](https://github.com/timrogers/litra-glow)
- [uhubctl README](https://raw.githubusercontent.com/mvp/uhubctl/master/README.md)
- [mvp/uhubctl](https://github.com/mvp/uhubctl/)
- [Venus Laowa Front LED Ring Light](https://www.adorama.com/ve25led.html)
- [Godox Ring72](https://www.bhphotovideo.com/c/product/1646208-REG/godox_ring72_macro_led_ring.html)
- [Opteka RL-12](https://www.bhphotovideo.com/c/product/1422187-REG/opteka_optrl12_rl_12_digital_macro_led.html)
