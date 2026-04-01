#!/usr/bin/env bash

HOST="root@192.168.1.130"
TEMPLATE="local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst"
# Check if template is in 'local' or 'local-lvm' or 'local-zfs' etc. 
# Usually Proxmox default is 'local:vztmpl/...'

echo "🚀 Initiating Master Deployment: 13 LXCs for 13 MCPs via Proxmox Host..."

run_ssh() {
    ssh -o StrictHostKeyChecking=no "$HOST" "$1"
}

# 1. Storage Check
STORAGE_POOL=$(run_ssh "pvesm status" | grep -i 'nvme' | awk '{print $1}' | head -n 1)
if [ -z "$STORAGE_POOL" ]; then
  STORAGE_POOL="local-lvm" # Common default
fi
echo "💾 Using pool: $STORAGE_POOL"

# 2. Universal Base Setup Function
setup_mcp_lxc() {
    local VMID=$1
    local NAME=$2
    local PORT=$3
    
    echo "---------------------------------------------------------"
    echo "📦 Provisioning $NAME (VMID $VMID) on port $PORT..."
    
    # Create LXC if not exists
    if run_ssh "pct status $VMID" &>/dev/null; then
        echo "⚠️ VMID $VMID already exists. Reinstalling..."
        run_ssh "pct stop $VMID || true"
        run_ssh "pct destroy $VMID"
    fi
    
    run_ssh "pct create $VMID $TEMPLATE --storage $STORAGE_POOL --hostname $NAME --net0 name=eth0,bridge=vmbr0,ip=dhcp --features nesting=1 --unprivileged 1 --memory 512 --swap 512"
    run_ssh "pct start $VMID"
    
    # Wait for networking
    sleep 10
    
    # Basic provisioning
    run_ssh "pct exec $VMID -- apt-get update"
    run_ssh "pct exec $VMID -- bash -c 'curl -fsSL https://deb.nodesource.com/setup_22.x | bash -'"
    run_ssh "pct exec $VMID -- apt-get install -y curl nodejs python3-pip python3-venv git"
    
    # Tailscale (if key provided)
    if [ -n "$TAILSCALE_AUTH_KEY" ]; then
        run_ssh "pct exec $VMID -- bash -c 'curl -fsSL https://tailscale.com/install.sh | sh'"
        run_ssh "pct exec $VMID -- tailscale up --authkey=$TAILSCALE_AUTH_KEY --reset" || true
    fi
}

# Array of MCPs to deploy
# VMID | NAME | PORT
mcps=(
    "2001|michael-mcp-litellm|5001"
    "2002|michael-mcp-filesystem|5002"
    "2003|michael-mcp-flatfilememory|5003"
    "2004|michael-mcp-comfyui|5004"
    "2005|michael-mcp-twitter|5005"
    "2006|michael-mcp-playwright|5006"
    "2007|michael-mcp-github|5007"
    "2008|michael-mcp-postgressql|5008"
    "2009|michael-mcp-bravesearch|5009"
    "2010|michael-mcp-sequentialthink|5010"
    "2011|michael-mcp-reddit|5011"
    "2012|michael-mcp-instagram|5012"
    "2013|michael-mcp-compiler|5013"
)

for mcp in "${mcps[@]}"; do
    IFS="|" read -r vmid name port <<< "$mcp"
    setup_mcp_lxc "$vmid" "$name" "$port"
    
    # Specific MCP configurations
    case "$name" in
        "michael-mcp-litellm")
            run_ssh "pct exec $vmid -- pip3 install litellm[proxy] --break-system-packages"
            run_ssh "pct exec $vmid -- bash -c \"cat << 'EOF' > /root/litellm_config.yaml
model_list:
  - model_name: custom-gamedev-model
    litellm_params:
      model: ollama/llama3.2
      api_base: http://192.168.1.141:11434
EOF\""
            ;;
        "michael-mcp-filesystem")
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-filesystem"
            run_ssh "pct exec $vmid -- mkdir -p /workspace"
            ;;
        "michael-mcp-flatfilememory")
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-memory"
            ;;
        "michael-mcp-postgressql")
            run_ssh "pct exec $vmid -- apt-get install -y postgresql postgresql-contrib"
            PG_PWD=${POSTGRES_PASS:-"mcp_secure_pass_2026"}
            run_ssh "pct exec $vmid -- sudo -u postgres psql -c \"CREATE USER influencer_admin WITH PASSWORD '$PG_PWD';\""
            run_ssh "pct exec $vmid -- sudo -u postgres psql -c \"CREATE DATABASE influencer_db OWNER influencer_admin;\""
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-postgres"
            ;;
        "michael-mcp-playwright")
            run_ssh "pct exec $vmid -- npx -y playwright install --with-deps chromium"
            ;;
        "michael-mcp-github")
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-github"
            ;;
        "michael-mcp-sequentialthink")
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-sequential-thinking"
            ;;
        "michael-mcp-compiler")
            run_ssh "pct exec $vmid -- mkdir -p /workspace"
            if [ -n "$HOST_GAME_PATH" ]; then
                run_ssh "pct set $vmid -mp0 $HOST_GAME_PATH,mp=/workspace"
            fi
            run_ssh "pct exec $vmid -- bash -c 'mkdir -p /opt/mcp && python3 -m venv /opt/mcp/venv && /opt/mcp/venv/bin/pip install mcp'"
            ;;
        "michael-mcp-comfyui")
            run_ssh "pct exec $vmid -- git clone https://github.com/joenorton/comfyui-mcp-server.git /opt/comfyui-mcp"
            run_ssh "pct exec $vmid -- bash -c 'cd /opt/comfyui-mcp && python3 -m venv venv && source venv/bin/activate && pip install -r requirements.txt'"
            ;;
        "michael-mcp-reddit")
            run_ssh "pct exec $vmid -- bash -c 'mkdir -p /opt/mcp && python3 -m venv /opt/mcp/venv && /opt/mcp/venv/bin/pip install mcp praw'"
            ;;
        "michael-mcp-instagram")
            run_ssh "pct exec $vmid -- bash -c 'mkdir -p /opt/mcp && python3 -m venv /opt/mcp/venv && /opt/mcp/venv/bin/pip install mcp instagrapi'"
            ;;
        "michael-mcp-bravesearch")
            run_ssh "pct exec $vmid -- npm install -g @modelcontextprotocol/server-brave-search"
            ;;
    esac
    
    # Generic Service Setup (Simplified for now, will need specific tweaks for each)
    # Most MCPs run via npx or python
    echo "✅ Setup for $NAME completed."
done

echo "========================================================="
echo "🎉 DEPLOYMENT COMPLETE!"
echo "All 13 LXCs are provisioned on Proxmox!"
