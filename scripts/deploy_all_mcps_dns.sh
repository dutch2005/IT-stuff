#!/usr/bin/env bash
set -e

echo "🚀 Starting DNS-Integrated 13-Container MCP Deployment with SSH access..."
LOGFILE="/home/molty/deploy_all_mcps_dns.log"
exec > >(tee -a "$LOGFILE") 2>&1

PROXMOX_HOST="192.168.1.130"
STORAGE_POOL="nvme1"
TEMPLATE_VMID=710
PIHOLE_VMID=114
OS_TEMPLATE="local:vztmpl/ubuntu-24.04-standard_24.04-2_amd64.tar.zst"
SSH_PUB_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFH4XqckhGTbCbYz9mPNCW2JiiyEnEiwiKhzb0uf4OxN molty@n8n-michael-openclaw"

# DNS Suffixes
INFRA_SUFFIX="infra.xtremeweb.xyz"
OPENCLAW_SUFFIX="openclaw.xtremeweb.xyz"
MCP_SUFFIX="mcp.xtremeweb.xyz"

# Infrastructure DNS
REDIS_IP="192.168.1.161"
DB_IP="192.168.1.160"
REDIS_DNS="redis.$INFRA_SUFFIX"
DB_DNS="db.$INFRA_SUFFIX"

run_pct() {
    ssh -o BatchMode=yes root@"$PROXMOX_HOST" "$@"
}

# 1. Helper to Register DNS in Pi-hole
register_dns() {
    local IP=$1
    local DOMAIN=$2
    echo "🌐 Registering $DOMAIN -> $IP in Pi-hole..."
    run_pct "pct exec $PIHOLE_VMID -- touch /etc/pihole/custom.list"
    run_pct "pct exec $PIHOLE_VMID -- bash -c \"if grep -q '$DOMAIN' /etc/pihole/custom.list; then sed -i 's/.*$DOMAIN/$IP $DOMAIN/' /etc/pihole/custom.list; else echo '$IP $DOMAIN' >> /etc/pihole/custom.list; fi\""
}

restart_pihole_dns() {
    echo "🔄 Restarting Pi-hole DNS to apply changes..."
    run_pct "pct exec $PIHOLE_VMID -- /usr/local/bin/pihole restartdns"
}

# 2. Register Infra & Existing OpenClaw
register_dns "$REDIS_IP" "$REDIS_DNS"
register_dns "$DB_IP" "$DB_DNS"
register_dns "192.168.1.173" "codex.$OPENCLAW_SUFFIX"
register_dns "192.168.1.174" "sentinel.$OPENCLAW_SUFFIX"
register_dns "192.168.1.175" "pixel.$OPENCLAW_SUFFIX"
register_dns "192.168.1.176" "architect.$OPENCLAW_SUFFIX"
register_dns "192.168.1.177" "gemini.$OPENCLAW_SUFFIX"
register_dns "192.168.1.178" "kimi.$OPENCLAW_SUFFIX"
register_dns "192.168.1.179" "test.$OPENCLAW_SUFFIX"
register_dns "192.168.1.180" "social.$OPENCLAW_SUFFIX"

# 3. Create/Update Template
if run_pct "pct status $TEMPLATE_VMID" >/dev/null 2>&1; then
    echo "✅ Template VMID $TEMPLATE_VMID already exists."
else
    echo "🛠️ Creating base template LXC ($TEMPLATE_VMID) on $STORAGE_POOL..."
    run_pct "pct create $TEMPLATE_VMID $OS_TEMPLATE --storage $STORAGE_POOL --hostname mcp-base-template --net0 name=eth0,bridge=vmbr0,ip=dhcp --unprivileged 1 --features nesting=1"
    run_pct "pct start $TEMPLATE_VMID"
    sleep 15
    run_pct "pct exec $TEMPLATE_VMID -- apt-get update"
    run_pct "pct exec $TEMPLATE_VMID -- DEBIAN_FRONTEND=noninteractive apt-get upgrade -y"
    run_pct "pct exec $TEMPLATE_VMID -- DEBIAN_FRONTEND=noninteractive apt-get install -y curl git python3-pip python3-venv build-essential redis-tools postgresql-client openssh-server"
    run_pct "pct exec $TEMPLATE_VMID -- bash -c 'curl -fsSL https://tailscale.com/install.sh | sh'"
    run_pct "pct stop $TEMPLATE_VMID"
fi

deploy_mcp_dns() {
    local NAME=$1
    local VMID=$2
    local IP=$3
    local PORT=$4
    local PIP_PKGS=$5
    local DOMAIN="$NAME.$MCP_SUFFIX"
    local SCRIPT_CONTENT=$(cat)

    echo "🚀 [VMID $VMID] Deploying $DOMAIN on $IP (Port $PORT)..."
    
    register_dns "$IP" "$DOMAIN"

    if run_pct "pct status $VMID" >/dev/null 2>&1; then
        echo "⚠️ $NAME (VMID $VMID) already exists. Recreating..."
        run_pct "pct stop $VMID --force" || true
        run_pct "pct destroy $VMID" || true
    fi

    run_pct "pct clone $TEMPLATE_VMID $VMID --hostname $NAME"
    run_pct "pct set $VMID --net0 name=eth0,bridge=vmbr0,ip=$IP/24,gw=192.168.1.1"
    run_pct "pct start $VMID"
    
    sleep 5
    
    # 🔓 Inject SSH Key
    echo "🔑 Injecting SSH public key..."
    run_pct "pct exec $VMID -- bash -c \"mkdir -p /root/.ssh && chmod 700 /root/.ssh && echo '$SSH_PUB_KEY' >> /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys\""

    if [ -n "$TAILSCALE_AUTH_KEY" ]; then
        run_pct "pct exec $VMID -- tailscale up --authkey=$TAILSCALE_AUTH_KEY --reset" || true
    fi

    run_pct "pct exec $VMID -- bash -c 'mkdir -p /opt/mcp && python3 -m venv /opt/mcp/venv'"
    if [ -n "$PIP_PKGS" ]; then
        run_pct "pct exec $VMID -- bash -c '/opt/mcp/venv/bin/pip install mcp $PIP_PKGS'"
    else
        run_pct "pct exec $VMID -- bash -c '/opt/mcp/venv/bin/pip install mcp'"
    fi

    if [[ "$PIP_PKGS" == *"playwright"* ]]; then
        run_pct "pct exec $VMID -- bash -c '/opt/mcp/venv/bin/playwright install --with-deps chromium'"
    fi

    local ESCAPED_PY=$(echo "$SCRIPT_CONTENT" | sed "s/'/'\\\\''/g")
    run_pct "pct exec $VMID -- bash -c \"cat << 'EOF_PY' > /opt/mcp/server.py
$ESCAPED_PY
EOF_PY\""

    run_pct "pct exec $VMID -- bash -c \"cat << 'EOF_SYS' > /etc/systemd/system/mcp.service
[Unit]
Description=$NAME Server
[Service]
WorkingDirectory=/opt/mcp
ExecStart=/opt/mcp/venv/bin/python server.py
Restart=always
User=root
Environment=REDIS_HOST=$REDIS_DNS
Environment=DB_HOST=$DB_DNS
Environment=REDDIT_CLIENT_ID=${REDDIT_CLIENT_ID:-}
Environment=REDDIT_CLIENT_SECRET=${REDDIT_CLIENT_SECRET:-}
Environment=REDDIT_USERNAME=${REDDIT_USERNAME:-}
Environment=REDDIT_PASSWORD=${REDDIT_PASSWORD:-}
Environment=INSTAGRAM_USERNAME=${INSTAGRAM_USERNAME:-}
Environment=INSTAGRAM_PASSWORD=${INSTAGRAM_PASSWORD:-}
[Install]
WantedBy=multi-user.target
EOF_SYS\""

    run_pct "pct exec $VMID -- systemctl daemon-reload"
    run_pct "pct exec $VMID -- systemctl enable --now mcp"
    echo "✅ $DOMAIN deployed!"
}

restart_pihole_dns

# --- BATCH 1: Core ---
deploy_mcp_dns "litellm" 711 "192.168.1.211" 5001 "litellm requests" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("LiteLLM_Gateway", port=5001)
@mcp.tool()
def route_to_ollama(prompt: str) -> str: return f"Routing {prompt} to Ollama..."
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "filesystem" 712 "192.168.1.212" 5002 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
import os
mcp = FastMCP("Filesystem", port=5002)
@mcp.tool()
def list_files(path: str) -> list[str]: return os.listdir(path) if os.path.exists(path) else []
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "memory" 713 "192.168.1.213" 5003 "redis" << 'EOF'
from mcp.server.fastmcp import FastMCP
import redis, os
mcp = FastMCP("Memory", port=5003)
r = redis.Redis(host=os.environ.get("REDIS_HOST", "localhost"), port=6379, db=0)
@mcp.tool()
def store_memory(key: str, value: str) -> str:
    try:
        r.set(key, value)
        return "Saved to Redis."
    except Exception as e: return str(e)
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "postgres" 718 "192.168.1.218" 5008 "psycopg2-binary" << 'EOF'
from mcp.server.fastmcp import FastMCP
import os
mcp = FastMCP("PostgreSQL", port=5008)
db_host = os.environ.get("DB_HOST", "localhost")
@mcp.tool()
def query_db(query: str) -> str: return f"Executing {query} on {db_host}..."
if __name__ == "__main__": mcp.run()
EOF

# --- BATCH 2: Game Dev ---
deploy_mcp_dns "playwright" 716 "192.168.1.216" 5006 "playwright" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("Playwright", port=5006)
@mcp.tool()
def capture_screenshot(url: str) -> str: return f"Screenshot logic for {url}"
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "github" 717 "192.168.1.217" 5007 "PyGithub" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("GitHub", port=5007)
@mcp.tool()
def list_repos() -> str: return "GitHub API integration here."
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "seq-thinking" 720 "192.168.1.220" 5010 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("SequentialThinking", port=5010)
@mcp.tool()
def think_step(step: str) -> str: return f"Processed step: {step}"
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "compiler" 723 "192.168.1.223" 5013 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
import subprocess
mcp = FastMCP("Compiler", port=5013)
@mcp.tool()
def compile_code(command: str) -> str:
    try: return subprocess.check_output(command, shell=True, text=True)
    except Exception as e: return str(e)
if __name__ == "__main__": mcp.run()
EOF

# --- BATCH 3: Social ---
deploy_mcp_dns "comfyui" 714 "192.168.1.214" 5004 "requests aiohttp" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("ComfyUI", port=5004)
@mcp.tool()
def trigger_generation(prompt: str) -> str: return f"Triggered ComfyUI with {prompt}"
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "twitter" 715 "192.168.1.215" 5005 "tweepy" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("Twitter", port=5005)
@mcp.tool()
def tweet(text: str) -> str: return "Tweeted: " + text
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "reddit" 721 "192.168.1.221" 5011 "praw" << 'EOF'
from mcp.server.fastmcp import FastMCP
import praw, os
mcp = FastMCP("Reddit", port=5011)
@mcp.tool()
def post_to_subreddit(subreddit: str, title: str, text: str) -> str:
    try:
        reddit = praw.Reddit(
            client_id=os.environ.get('REDDIT_CLIENT_ID'),
            client_secret=os.environ.get('REDDIT_CLIENT_SECRET'),
            username=os.environ.get('REDDIT_USERNAME'),
            password=os.environ.get('REDDIT_PASSWORD'),
            user_agent=f"mcp-agent:v1.0 (by /u/{os.environ.get('REDDIT_USERNAME', 'unknown')})"
        )
        submission = reddit.subreddit(subreddit).submit(title, selftext=text)
        return f"Success: Posted to r/{subreddit}. URL: {submission.url}"
    except Exception as e: return f"Error: {str(e)}"
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "instagram" 722 "192.168.1.222" 5012 "instagrapi redis" << 'EOF'
from mcp.server.fastmcp import FastMCP
from instagrapi import Client
import os, redis
mcp = FastMCP("Instagram", port=5012)
cl = Client()
try:
    r = redis.Redis(host=os.environ.get("REDIS_HOST", "127.0.0.1"), port=6379, db=1)
    session_data = r.get("insta_session")
    if session_data: cl.set_settings(eval(session_data.decode('utf-8')))
    else:
        u, p = os.environ.get('INSTAGRAM_USERNAME'), os.environ.get('INSTAGRAM_PASSWORD')
        if u and p:
            cl.login(u, p)
            r.set("insta_session", str(cl.get_settings()))
except Exception as e: print(f"Login failed: {e}")
@mcp.tool()
def upload_instagram_photo(image_path: str, caption: str) -> str:
    try:
        media = cl.photo_upload(image_path, caption)
        return f"Success: Uploaded. Media ID: {media.pk}"
    except Exception as e: return f"Error: {str(e)}"
if __name__ == "__main__": mcp.run()
EOF

deploy_mcp_dns "brave" 719 "192.168.1.219" 5009 "requests" << 'EOF'
from mcp.server.fastmcp import FastMCP
import requests
mcp = FastMCP("BraveSearch", port=5009)
@mcp.tool()
def search(query: str) -> str: return f"Searching Brave for {query}..."
if __name__ == "__main__": mcp.run()
EOF

restart_pihole_dns

echo "========================================================="
echo "🎉 ALL 13 MCP CONTAINERS DEPLOYED WITH FULL DNS & SSH!"
echo "📡 INFRA: $REDIS_DNS | $DB_DNS"
echo "📡 CHECK LOGS: /home/molty/deploy_all_mcps_dns.log"
echo "========================================================="
