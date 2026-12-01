# Setup and Operations

This guide covers installing and maintaining the Strix Halo cluster. The controller owns the shared LLM model files; the peer mounts them over the private USB4 network.

## Requirements

- Two AMD Strix Halo systems with Ubuntu 26.04.1 or later.
- A USB4 data connection between nodes. The tested verifier target is at least 8 Gbit/s. I use [This Cable](https://link.amazon/B03prmZHS)
- A trusted private LAN. The default `comfyui` and `xfer` shares are anonymous and read/write; do not expose them to public networks.
- The same Linux account and compatible permissions on both nodes.
- Controller storage for one model set: approximately 124 GiB free for Q4 or 134 GiB for Q5 during a fresh download. The peer does not need a duplicate model copy.

The model, vision projector, and MTP draft head are stored once under `/srv/models/Qwen3.8-Flash-Next` on the controller. The peer mounts that directory read-only over NFS on USB4. Each node still loads model data into its own memory for local inference.

## Install

Copy the scripts to both systems. Replace `<linux-user>`, `<controller-host>`, and `<peer-host>` with your values. Keep the same model tier and relevant options on both nodes.

### 1. Prepare the nodes

Run on the controller first, then the peer:

```bash
sudo bash setup-environment.sh --role server --user <linux-user>
sudo bash setup-environment.sh --role peer --user <linux-user>
```

Reconnect the USB4 cable if setup requires a reboot, then verify each node:

```bash
sudo bash verify-environment.sh
```

### 2. Install model serving

Run the controller command to completion before starting the peer command. The controller downloads and verifies the model artifacts, exports them read-only, and installs its local inference server. The peer mounts the exported store and installs its own server without downloading another model set.

```bash
sudo bash setup-qwen3d8.sh --role server --user <linux-user> --quant Q5 --context 512 --kv-cache q8_0 --skip-foundation
sudo bash setup-qwen3d8.sh --role peer --user <linux-user> --quant Q5 --context 512 --kv-cache q8_0 --skip-foundation
```

The commands above assume the foundation step already ran. If it did not, omit `--skip-foundation` and let the installer run `setup-environment.sh`.

To use Q4, set `--quant Q4` on both nodes. The model tier, context, KV-cache type, and slot configuration should match across the cluster.

The default model path is `/srv/models/Qwen3.8-Flash-Next`. Set `MODEL_ROOT` or pass `--model-root` consistently on both nodes if you need a different path. The controller exports that path only to its configured USB4 peer; the peer's mount is read-only.

If Hugging Face authentication is required, make `HF_TOKEN` available to the controller's `sudo` invocation:

```bash
sudo --preserve-env=HF_TOKEN bash setup-qwen3d8.sh --role server --user <linux-user> --quant Q5 --context 512 --kv-cache q8_0 --skip-foundation
```

### 3. Optional ComfyUI

Install the shared ComfyUI workspace and local ComfyUI services. Run the controller first, then the peer:

```bash
sudo bash setup-comfyui.sh --server <controller-host> --peer <peer-host> --role server --service-mode active --user <linux-user>
sudo bash setup-comfyui.sh --server <controller-host> --peer <peer-host> --role peer --service-mode active --user <linux-user>
```

The controller hosts the NFS workspace and optional Windows SMB share. The peer mounts the workspace over USB4. Python environments, user data, and runtime state remain local to each node.

### 4. Optional dashboard

Install the node agent on both systems and the web dashboard on the controller:

```bash
sudo bash dashboard/setup-dashboard.sh --role server --dashboard-host 0.0.0.0
sudo bash dashboard/setup-dashboard.sh --role peer
```

Open `http://<controller-host>:7860` from your trusted LAN. Configure basic authentication if dashboard access should be restricted.

## Model storage and existing installations

New installations use one controller copy of the model, projector, and MTP head. The peer uses the same artifacts through a read-only NFS mount and does not need equivalent local free space for model downloads.

When converting an existing cluster, install the updated model setup on the controller first and then the peer. Old peer-local artifacts are not deleted automatically. The NFS mount hides files underneath its mount point, but those files still consume disk space. To reclaim that space safely:

1. Stop the peer inference service and its model-root automount.
2. Unmount the shared model directory.
3. Inspect the local files and remove only confirmed duplicate artifacts.
4. Remount the shared directory and start the peer service.

Do not remove files from `/srv/models` while the shared NFS mount is active; that path refers to the controller's shared store while mounted.

## Verify and operate

Useful commands after installation:

```bash
sudo qwen3d8-status
sudo usb4-cluster-status
sudo bash verify-environment.sh
```

The controller exposes the shared inference API and Open WebUI. ComfyUI is available on each node at port `8188`; the controller's workspace is available to Windows clients at `\\<controller-host>\comfyui` when SMB sharing is enabled.

## Further reading

- [Dashboard usage, tests, and controls](../dashboard/README.md)
- [Installer overview](installers.md)
- [ComfyUI compatibility patch](../patches/README.md)
