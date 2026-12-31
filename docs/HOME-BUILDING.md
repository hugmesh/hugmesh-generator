# Home and building management

Status: the service works: Home Assistant, the building BFF, the web app at `/building`, and the screen that puts people into rooms. Devices, scenes, cameras, building addresses, wall terminals, voice, ESP32 images and TVs are still a plan. The work is tracked in the epic linked at the end.

## Setting it up on a mesh

1. Switch the `home` service on for the mesh. The mesh then connects itself: a job makes Home Assistant's owner account, puts its login and a token in Vault, and restarts the building BFF. The app answers "not connected" until that is done.
2. Only if somebody already made Home Assistant's owner account by hand: run `scripts/home-assistant-connect.sh` and paste a token of that account.
3. Run `scripts/home-assistant-open.sh --show-login` and open the address it prints. Home Assistant has no public address: the mesh lets only the building BFF reach it, so this command forwards its pages to your own computer until you press Ctrl+C.
4. In Home Assistant, make the floors and the areas (rooms). Give each room one label that starts with `building`, such as `building main house`. The rooms with that label are the building `main-house`.
5. Give people a home role (`ROLE_HOME`, `ROLE_HOME_MANAGER`, `ROLE_HOME_CAMERA` or `ROLE_HOME_KIOSK`) in the admin console or in Casdoor.
6. Open `/building`. An administrator gives a manager a whole building; a manager puts people into its rooms. Taking someone out works at once.

**One domain.** A mesh runs one Home Assistant, so the building app belongs to one domain: it answers on that domain's addresses (the domain and every name under it), and elsewhere every `/bff/home/**` call answers 403 "Home and building management is not switched on for this domain."

- In the Studio (GUI or text face), tick **home** on that domain's own services page. That switches the service on for the build and names the domain. Ticking it for two domains is refused at the build, by name.
- On the command line, `make` or the text menu: `--optional-services "… home" --home-domain shop.example` (x86 and rpi5 node images; make and the menu take it as an extra flag).
- On a running mesh, a superadmin changes it in the admin console, on **Home and buildings**. The build's choice is stored once, at the home BFF's first start, and a later start never overwrites a change made there.
- With no domain chosen, the app answers on every domain, as it did before this option.

A domain can switch on **Home and building management**. A mesh then runs Home Assistant for the devices, and HugMesh puts its own sign-in, its own web app and its own wall-terminal kiosk in front of it. People sign in once, as they do everywhere else on the mesh.

## What the option gives a domain

- **A web app** for rooms, devices, scenes and cameras, in the same look as the rest of the domain.
- **Buildings and rooms.** A domain can describe more than one building, each with an address, and name the rooms in each.
- **Wall terminals.** A small touchscreen computer (a Frite image, an Orange Pi, a Raspberry Pi, or another supported board) boots into a full-screen kiosk showing one room.
- **TVs.** A TV that Home Assistant can reach (Cast, Android TV, webOS, Samsung, and the others Home Assistant supports) becomes a screen the app can show a dashboard or a camera on.
- **ESP32 devices.** The Studio builds an ESP32 image that already knows the domain, so a sensor, relay or display joins on first power-up.
- **Cameras.** Almost any networked camera (ONVIF or RTSP) is added by address and shown in the app.

## The pieces

```mermaid
flowchart LR
  P["👤 People: browser or wall terminal"] --> GW["🌐 Gateway: one sign-in"]
  GW --> UI["🖥️ Building app: our Angular UI"]
  UI --> BFF["⚙️ Building BFF: rooms, buildings, kiosks"]
  BFF --> HA["🏠 Home Assistant: devices and automations"]
  HA --> D["📡 Devices: TVs, lights, sensors, cameras"]
  E["📟 ESP32 boards: our image"] --> HA
```

Everything here follows the pattern the other optional services use: a service in the catalogue, a cluster app with its manifests, a UI repo, a BFF repo, route rules in the gateway, and a role in the sign-in system.

- **Home Assistant** runs as its container (Home Assistant Core). The Supervisor and its add-on store are not used: HugMesh runs the extra services it needs (camera streaming, ESP32 firmware building) as its own cluster apps.
- **The building BFF** is the only thing that talks to Home Assistant. It holds one long-lived Home Assistant token as a cluster secret (by reference, never in a config or a log), turns the signed-in person's role into what they may see and do, and exposes a small API to the UI. Home Assistant provides its own REST and WebSocket API, so no fronting API is written for it. Where a device or service provides none, the BFF is the front.
- **The building UI** is an Angular app, a federated remote of the host shell like the other service UIs. It never talks to Home Assistant directly.

## Rooms, buildings and addresses

Home Assistant already has **areas** (rooms) and **floors**. It has no notion of a building or a postal address, so HugMesh keeps those itself:

| Thing | Where it lives |
|---|---|
| Room | a Home Assistant area; the BFF reads it |
| Floor | a Home Assistant floor |
| Building and its address | the building BFF's own database table |
| Which room is in which building | a Home Assistant label on the area, set in Home Assistant |

So one domain can run several buildings, each with an address, and a device, room or camera belongs to exactly one.

## Wall terminals (kiosks)

A kiosk is a minimal desktop: a Wayland compositor, one browser window in kiosk mode, nothing else on screen. It starts on boot, signs in as a **kiosk account for one room**, and opens the building app at that room. It restarts the browser if it dies, blanks the screen on a schedule, and shows a clear message when the mesh is unreachable.

- It is built by the existing image builder as a desktop profile, for Frite (x86), Orange Pi and Raspberry Pi boards.
- A kiosk account can see and control only its own room, and cannot reach the admin console.
- A terminal is registered to a domain and a room in the Studio (and later in the admin console), like any other device.

## ESP32 devices

The Studio builds an ESPHome firmware image for the domain: the domain's Wi-Fi details and an API encryption key are baked in, so a new board connects and shows up in Home Assistant by itself. The key is generated per device and kept as a secret by reference.

## TVs and cameras

- **TVs:** through the Home Assistant integrations for the TV's make. The app shows a TV as a media player with a "show this room" action.
- **Cameras:** added by an RTSP or ONVIF address, or found on the network. Streaming goes through go2rtc (which Home Assistant already bundles), so a browser can play it. Recording and object detection are a later, separate service.

## Roles and which rooms a person can use

Roles follow the rest of the mesh and are seeded in Casdoor with the others:

| Role | Who it is for |
|---|---|
| `ROLE_HOME` | a home or building user: sees and controls the rooms they are given |
| `ROLE_HOME_MANAGER` | looks after a building: every room of the buildings they manage, and its terminals |
| `ROLE_HOME_CAMERA` | may open camera feeds; kept apart so it can be given out sparingly |
| `ROLE_HOME_KIOSK` | a wall terminal's own account, for one room only |

A role says *that* someone may use the app. **Which rooms** is a second, finer grant, and it is kept in Casdoor too: one Casdoor group per room, named `home--<building>--<room>`, and a person is in the groups for the rooms they may use. A manager's building is a group per building, `home--<building>`, which covers every room in it.

The building BFF reads the person's groups from Casdoor on each request and checks the room of every device, scene or camera against them, so removing someone from a room takes effect at once. The UI hides what a person may not use, but the BFF is what refuses it. A superadmin edits these groups from the admin console (and from the Studio for a first setup); a building manager can grant rooms inside their own buildings.

## Voice profiles

A person can have **one voice profile**. It is opt-in: nothing is recorded until they enrol, and they can delete it at any time.

- At a terminal, the profile lets the mesh tell who is speaking, so the right rooms and scenes apply without typing. If the voice is not recognised, the terminal asks the person to sign in instead.
- The profile (the enrolment samples and the voice fingerprint made from them) is stored by the building BFF, encrypted at rest, tied to the Casdoor account, and never leaves the mesh. It is never written to a log, a saved config or a manifest.
- A voice alone never unlocks a door, disarms an alarm or opens a camera. Those still need a signed-in session.
- Speech itself (wake word, speech to text, text to speech) uses Home Assistant's voice pipeline. Telling speakers apart is a separate small service HugMesh adds, since Home Assistant does not do it on its own.

## Voice hardware: offline voice modules

Some rooms want voice control without a microphone array and a speech pipeline. A small offline voice module listens for a **wake-up word** and a list of spoken commands, with no cloud and no speech pipeline. We support two, and the design takes any module of the same kind:

| Module | Link | Boards its listing names |
|---|---|---|
| Yahboom AI voice recognition module (custom wake-up word, voice broadcast) | serial or I2C | Jetson, Raspberry Pi, ESP32, STM32 |
| Gravity offline language-learning voice recognition sensor (the DFRobot module) | I2C or UART | micro:bit, Arduino, ESP32 |

Both are small boards with their own microphone and speaker. The software side is one driver per module that turns a recognised phrase into the same thing: an event carrying the room and the command number.

How it fits:

- **On an ESP32** the module is wired to the board, and the ESP32 image (see below) reports each recognised command to Home Assistant as an event. A command such as "lights on" is then an ordinary Home Assistant automation for that room. Replies are sent back to the module to speak.
- **On a terminal board** (Frite, Raspberry Pi, Orange Pi, Jetson) a small service reads the module's serial port and does the same through the building BFF.
- **Rooms:** a module belongs to one room, so a command from it can only act on that room's devices. It follows the same room grants as everything else.

What it is not: it recognises a fixed phrase list, not a person. It cannot tell speakers apart, so it does not replace voice profiles, and nothing it hears can unlock, disarm or open a camera. Free speech (a spoken question, a sentence that is not in the list) still goes through Home Assistant's voice pipeline.

For each module, two things are confirmed against its data sheet before the first image is built, because the listings do not state them: the exact serial or I2C protocol and its command-list format, and whether the wake word and phrases can be changed from our side (the Gravity sensor's name suggests it can learn phrases, the Yahboom one lists a custom wake-up word) or only through the maker's own tool. I read only the product titles, not the pages. The Studio shows the module only for boards where it is wired up.

## Boards

Home and building management has two halves, and they run on different boards.

- **The service** (Home Assistant, the BFF and the UI) runs on any mesh node that runs the other optional services: x86-64 and arm64 boards. It needs the same memory the other services do, so the smallest boards are fine as sensor or terminal hosts but not as the node that runs it.
- **The wall terminal** runs on boards that have a display output and enough memory for a browser: Frite, Raspberry Pi 5, Orange Pi 3 LTS, 4 LTS and 5, Jetson, and x86-64. The other Orange Pi boards (Zero 2, Zero 2W and Zero 3) are supported as sensor and relay hosts, and as terminals where a display is attached; the exact list is confirmed board by board when the kiosk profile is built, and the Studio only offers the profile where it works.

The option lands in every build channel at once, as the build matrix requires: the command line, `make`, the text menu and the Studio, with a row in the matrix. Armv7 and RISC-V have no image builder yet, so they are out of scope until they do.

## Access to cameras and the kiosk

Camera feeds need `ROLE_HOME_CAMERA` and the room grant. A kiosk account can see and control only its own room and cannot reach the admin console.

## Plan

1. The service: a catalogue entry, a cluster app for Home Assistant and its secrets, gateway routes, the four roles and the room groups in Casdoor, and the per-domain option in all four build channels, the Studio (GUI and text face) and the admin console.
2. The building BFF and UI: sign-in, rooms, devices and scenes, with the room check.
3. Buildings and addresses.
4. The kiosk desktop profile and terminal registration, board by board.
5. Voice profiles and the offline voice modules.
6. ESP32 images.
7. Cameras, then TVs.

Open questions are listed on the epic, not here.
