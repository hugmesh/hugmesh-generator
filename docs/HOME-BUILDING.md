# Home and building management (design)

Status: design and plan. Nothing in this page is built yet; the work is tracked in the epic linked at the end.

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
| Room | a Home Assistant area; the BFF reads and edits it |
| Floor | a Home Assistant floor |
| Building and its address | the building BFF's own database table |
| Which room is in which building | a Home Assistant label on the area, set by the BFF |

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

## Access

Roles follow the rest of the mesh: a member sees their rooms, a building manager sees every room of a building, and only a superadmin adds buildings or kiosks. Camera feeds need their own role so they can be given out sparingly. The exact role names are decided with the first slice.

## Plan

1. The service: a catalogue entry, a cluster app for Home Assistant and its secrets, gateway routes and roles, a per-domain Studio option (GUI and text face), and the option in the admin console.
2. The building BFF and UI: sign-in, rooms, devices and scenes.
3. Buildings and addresses.
4. The kiosk desktop profile and terminal registration.
5. ESP32 images.
6. Cameras, then TVs.

Open questions are listed on the epic, not here.
