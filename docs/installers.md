# Installer Overview

The installers compose the cluster from independent, rerunnable components. Run the controller (`server`) role first where a shared resource is created, then configure the peer.

| Script | Purpose |
| --- | --- |
| `setup-environment.sh` | Private USB4 networking, SSH, XRDP, Samba file drop, and firewall setup |
| `setup-qwen3d8.sh` | ROCm, llama.cpp, shared model storage, local llama-server, and controller API router / Open WebUI |
| `setup-comfyui.sh` | Local ComfyUI services with a shared NFS workspace and optional Windows SMB share |
| `dashboard/setup-dashboard.sh` | Node telemetry agents, controller dashboard, diagnostics, capacity tests, and service controls |
| `verify-environment.sh` | Cluster environment checks, including network and USB4 validation |

Use each script's `--help` option to see supported options. The model installer supports Q4 and Q5 tiers; apply the same tier and server settings on both nodes. For complete command examples and setup order, see the [setup guide](setup.md).

## Shared model artifacts

The controller downloads, verifies, and exports model files beneath `/srv/models/Qwen3.8-Flash-Next`. The peer mounts that directory read-only over USB4 NFS. Both nodes use local inference servers and local memory; model request traffic to the peer traverses USB4.

## ComfyUI workspace

The controller exports `/srv/comfyui` to the peer over NFS. It may also expose the workspace over SMB to Windows clients as `\\<controller-host>\comfyui`. Each node keeps its Python environment and runtime state locally.

## Dashboard

The dashboard is independent of the provisioning scripts. It provides telemetry, configuration/runtime/USB4 checks, per-node capacity measurements, token-rate history, and guarded restart controls. See the [dashboard guide](../dashboard/README.md).
