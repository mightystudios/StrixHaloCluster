# Strix Halo Cluster

**Two Bosgame M5 Strix Halo PCs. One shared AI cluster.**

These are the scripts I use to run two matching instances of local LLM inference and ComfyUI side by side, with shared model storage over USB4 and a single API for both inference nodes.

A dashboard helps me monitor the health and status of the cluster, which is also configured for 24/7 operation with log rotation and other quality-of-life additions.

![Cluster dashboard](./dashboard/dashboard.png)

[Quick start](#quick-start) | [Features](#features) | [Dashboard](#dashboard) | [Benchmarks](#benchmarks) | [Full setup guide](docs/setup.md)

## Features

- **Turnkey scripts.*** Start with a fresh Ubuntu install and the scripts handle all the rest.
- **One shared model library.** The controller stores one copy of the LLM, projector, and MTP head; the peer reads them over USB4 NFS.
- **Two local inference servers.** Each node loads the shared artifacts into its own memory. A slot-aware router checks both servers' live slot status and atomically reserves an idle slot for each inference request through one OpenAI-compatible endpoint.
- **Content generation alongside inference.** Run ComfyUI on both nodes with one shared workspace for models, custom nodes, workflows, inputs, and outputs.
- **Cluster at a glance.** Monitor health, resources, USB4, and per-node inference capacity from the dashboard.
- **Made for Strix Halo.** Setup scripts configure the private USB4 link, ROCm, llama.cpp, ComfyUI, and supporting services.
- **Easy Remote Use.** Setup scripts enable folder shares and remote desktop access for local Windows LAN clients to ease maintenance and interfacing with ComfyUI. SSH can be enabled on demand.

## Quick start

Tested with two Strix Halo nodes (Bosgame M5) connected over USB4 and running Ubuntu 26.04.1 or later. Start on a trusted private LAN; the default file shares are read/write.

A suitable USB4 data cable is required between the Bosgame M5 PCs. I use [This One](https://link.amazon/B03prmZHS) which enables a 9Gbps connection. See Caveats section for notes on the Bosgame M5 USB4 ports vs true Thunderbolt. 

Start with a fresh install of Ubuntu Linux 26.04.1 or later on each node in the cluster. 
Add the same local user account to each machine.
Run setup on the controller first, then the peer. Use the same Linux account and model tier on both:

```bash
# Prepare both nodes; complete the controller setup before configuring the peer.
sudo bash setup-environment.sh --role server --user <linux-user>
sudo bash setup-environment.sh --role peer --user <linux-user>

# Install the model stack: controller downloads once; peer mounts shared files.
sudo bash setup-qwen3d8.sh --role server --user <linux-user> --quant Q5 --context 512 --kv-cache q8_0 --skip-foundation
sudo bash setup-qwen3d8.sh --role peer --user <linux-user> --quant Q5 --context 512 --kv-cache q8_0 --skip-foundation

# Optional: install ComfyUI on both nodes.
sudo bash setup-comfyui.sh --server <controller-host> --peer <peer-host> --role server --service-mode active --user <linux-user>
sudo bash setup-comfyui.sh --server <controller-host> --peer <peer-host> --role peer --service-mode active --user <linux-user>

# Optional: install the dashboard on the controller and peer.
sudo bash dashboard/setup-dashboard.sh --role server --dashboard-host 0.0.0.0
sudo bash dashboard/setup-dashboard.sh --role peer
```

> [!IMPORTANT]
> Complete controller model setup before starting peer model setup. The peer mounts the controller's model store; it does not download another copy.

See the [full setup guide](docs/setup.md) for storage estimates, network requirements, upgrades, and troubleshooting.

**Note that the initial boot after setup can be very slow. It can take over an hour to download and install the LLM model into memory.**

## Remote Access and File Share

Remote Desktop access for Linux and Windows users is installed as part of the setup scripts.

For ease of use, each node also shares a local folder to the LAN with read/write access:  
`\\<EITHER_NODE>\xfer`  
`XRDP: <EITHER_NODE>:3389`

OpenSSH server is installed and enabled by setup-environment.sh  
`SSH: <node>:22`

## ComfyUI

Each node can also contain an optional ComfyUI server in the remaining VRAM (size will depend on the LLM model and quant selected). 

`http://<EITHER_NODE>:8188`

The ComfyUI folder system is shared to the local LAN for ease of use. It can be accessed from Windows or Linux machines  
`\\<YOUR_SERVER_NODE>\comfyui`

## Dashboard

The Gradio dashboard brings together node health, model loading, active slots, memory, temperatures, disks, services, and USB4 status. Run on-demand checks for configuration, runtime, capacity, and link throughput. Capacity tests report median prompt and generation rates for each node.

Install with `dashboard/setup-dashboard.sh`. See the [dashboard guide](dashboard/README.md) for configuration and controls.

The dashboard can be accessed anywhere on the local LAN as:  
`http://<YOUR_SERVER_NODE>:7860/`

Tools for managing the cluster and running tests can be found at the bottom of the dashboard:

![sample dashboard](./dashboard/controls.png)

## Benchmarks

The included capacity test measures each node in turn; the USB4 test measures the private link. Results depend on model tier, context, workload, and hardware. 

qwen3.8-flash-next-q5 AP-Q5_K_M 512 Ki conext
- Prompt rate: 345.9 tok/s	
- Generation rate: 39.7 tok/s	
- Aggregate wall throughput: 237.5 tok/s

## Caveats

The [Bosgame M5](https://strixhalo.wiki/Hardware/PCs/Bosgame_M5/) was selected as it was the least expensive 128GB Strix Halo option available in Aug 2026. However, it is limited by 2.5Gbps Ethernet and generic 20Gbps USB4 (not true Intel Thunderbolt). [OdinLink](https://github.com/Geramy/OdinLink-Five) is not compatible. TCP-over-USB4 has been the only workable option tested so far. These scripts are specific to that hardware and other [Sixunited AXB35](https://strixhalo.wiki/Hardware/Boards/Sixunited_AXB35/) motherboard systems.

```
This is all configured for a trusted, private LAN environment. No security measures are taken beyond basic firewall settings and disabling Wi-Fi/Bluetooth radios. The xfer and comfyui shares are anonymous and read/write. This is not a configuration to expose to the internet or public networks.
```

The XFCE desktop installed for Ubuntu is bare-bones and ugly, but uses very little GPU and memory. I chose this to keep as many resources free for the AI models as possible.



## Project docs

- [Full setup and operations guide](docs/setup.md)
- [Dashboard guide](dashboard/README.md)
- [Installer overview](docs/installers.md)
- [Hunyuan3D compatibility patch](patches/README.md)

---

 
If you enjoy this project, please consider:

<a href="https://www.buymeacoffee.com/mighty_studios" target="_blank">
  <img src="https://cdn.buymeacoffee.com/buttons/default-yellow.png" alt="Buy Me A Coffee" height="41" width="174">
</a>

<small>(The joy I get from a free latte is incredible)</small> 
