# EasyClaws - KVM VM Deployment Tool

A streamlined bash script for deploying Ubuntu VMs with cloud-init on KVM/libvirt, optimized for [OpenClaw](https://github.com/openclaw/openclaw) development environments.

## Features

- 🚀 **Fast VM deployment** with cloud-init provisioning
- 📦 **Template-based configuration** (swap, openclaw, jupyter, aiagent, devtools)
- 🔧 **Composable templates** - mix and match capabilities
- 🌐 **Automatic SSH configuration** - instant connectivity
- 📊 **Post-deployment verification** - ensures services are running
- 🧹 **Clean lifecycle management** - create, list, destroy

## Prerequisites

### Required packages
```bash
sudo apt install virtinst libvirt-daemon-system libvirt-clients qemu-kvm xorriso
```

### Base image
Download Ubuntu 25.10 (Oracular) cloud image:
```bash
wget https://cloud-images.ubuntu.com/oracular/current/oracular-server-cloudimg-amd64.img -O questing-server-cloudimg-amd64.img
```

Place it in the same directory as `deployopenclaw.sh`.

## Quick Start

### 1. Configure SSH access

**Important:** Before creating VMs, configure your SSH key in `templates/base.yaml`:

```bash
# Edit templates/base.yaml and add your SSH public key
# Get your public key with: cat ~/.ssh/id_ed25519.pub
nano templates/base.yaml
```

Change the password from `changeme` to something secure, or disable password authentication entirely.

See `templates/base.yaml.example` for a detailed configuration template.

### 2. Create a VM

```bash
# Default: 8GB RAM, 80GB disk, 4 vCPUs, with swap + openclaw templates
./deployopenclaw.sh create my-vm

# Custom resources and templates
./deployopenclaw.sh create ai-dev \
  --ram 16384 \
  --disk 100 \
  --vcpus 8 \
  --template swap \
  --template openclaw \
  --template aiagent \
  --template jupyter

# Quick test VM
./deployopenclaw.sh create test --ram 2048 --disk 20 --vcpus 2 --template devtools
```

### 3. Connect

SSH config is automatically updated:
```bash
ssh my-vm
```

## Available Templates

Templates are composable - specify multiple `--template` flags to combine them.

| Template | Description |
|----------|-------------|
| `base` | Always included - SSH, user setup, timezone, system updates |
| `swap` | 2GB swap file |
| `openclaw` | Node.js v22, pnpm, openclaw CLI, repo clone |
| `jupyter` | Jupyter notebook server on port 8888 (no auth by default) |
| `aiagent` | Full AI agent toolkit: rg, gh, docker, jq, yq, build tools, debugging tools |
| `devtools` | Common dev utilities: htop, tmux, vim, jq, tree |

**Default templates if none specified:** `swap` + `openclaw`

### Template Examples

```bash
# Minimal dev environment
./deployopenclaw.sh create minimal --template devtools

# Full AI agent workstation
./deployopenclaw.sh create agent --template all

# Jupyter data science environment
./deployopenclaw.sh create jupyter-01 --template swap --template jupyter
```

## Commands

```bash
# Create a VM
./deployopenclaw.sh create <name> [flags]

# List all VMs
./deployopenclaw.sh list

# Get VM details
./deployopenclaw.sh status <name>

# SSH into a VM
./deployopenclaw.sh ssh <name>

# Destroy a VM (deletes all data)
./deployopenclaw.sh destroy <name>

# Remove legacy files
./deployopenclaw.sh cleanup
```

## Configuration

### defaults.conf

Set default values to avoid passing flags every time:

```bash
RAM=16384
DISK=100
VCPUS=8
# TEMPLATES=(swap openclaw jupyter)  # Uncomment to override default
```

### Create flags

| Flag | Description | Default |
|------|-------------|---------|
| `--ram N` | RAM in MB | 8192 |
| `--disk N` | Disk size in GB | 80 |
| `--vcpus N` | Number of vCPUs | 4 |
| `--template NAME` | Template to include (repeatable) | swap, openclaw |
| `--no-start` | Don't start VM after creation | false |
| `--no-wait` | Start but don't wait for cloud-init | false |

## How It Works

1. **Builds a cloud-init seed ISO** by combining:
   - `base.yaml` (always included)
   - Selected template layers (multipart MIME if multiple)
2. **Creates a VM** using the Ubuntu cloud image as backing storage
3. **Attaches the seed ISO** for cloud-init provisioning
4. **Waits for cloud-init** to complete (configurable)
5. **Verifies deployment** by checking template-specific services
6. **Updates SSH config** for easy access

## Security Notes

⚠️ **Before deploying:**
- Configure `templates/base.yaml` with your SSH key
- Change the default password or disable password auth
- Consider disabling Jupyter's no-auth mode for `jupyter.yaml` if exposing to network

The `base.yaml` file is tracked in git with placeholder values. Your personal configuration is in `.gitignore` to prevent accidental commits.

## Troubleshooting

### VM not getting an IP
```bash
virsh domifaddr <vm-name>
virsh console <vm-name>  # Login: ubuntu / (your password)
```

### Cloud-init logs
```bash
ssh <vm-name> 'sudo cat /var/log/cloud-init-output.log'
```

### Template not working
Verify the template file exists and has valid YAML:
```bash
ls templates/
cat templates/<template-name>.yaml
```

## Project Structure

```
.
├── deployopenclaw.sh       # Main script
├── defaults.conf           # Default configuration values
├── templates/              # Cloud-init template layers
│   ├── base.yaml          # Core configuration (SSH, users)
│   ├── base.yaml.example  # Configuration template
│   ├── swap.yaml          # Swap file setup
│   ├── openclaw.yaml      # OpenClaw environment
│   ├── jupyter.yaml       # Jupyter notebook
│   ├── aiagent.yaml       # AI agent toolkit
│   └── devtools.yaml      # Development utilities
├── .seeds/                # Generated seed ISOs (runtime)
└── .deployed              # Tracked VM names (runtime)
```

## Contributing

This is a personal deployment tool open-sourced for the OpenClaw community. Contributions welcome!

## Links

- [OpenClaw](https://github.com/openclaw/openclaw) - The AI-powered development assistant
- [cloud-init docs](https://cloudinit.readthedocs.io/)
- [Ubuntu cloud images](https://cloud-images.ubuntu.com/)
