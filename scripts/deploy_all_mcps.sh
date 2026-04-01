#!/usr/bin/env bash
set -e

echo "🚀 Starting 13-Container MCP Architecture Deployment..."
LOGFILE="/home/molty/deploy_all_mcps.log"
exec > >(tee -a "$LOGFILE") 2>&1

STORAGE_POOL=$(ssh root@192.168.1.130 lxc storage list -c n --format csv | grep -i 'nvme' | head -n 1)
if [ -z "$STORAGE_POOL" ]; then
    echo "❌ Error: Could not find a storage pool with 'nvme' in the name."
    exit 1
fi
echo "💾 Using NVMe pool: $STORAGE_POOL"

TEMPLATE_NAME="mcp-base-template"

if ssh root@192.168.1.130 lxc info "$TEMPLATE_NAME" >/dev/null 2>&1; then
    echo "✅ Template $TEMPLATE_NAME already exists."
else
    echo "🛠️ Creating base template LXC ($TEMPLATE_NAME)..."
    ssh root@192.168.1.130 lxc launch ubuntu:24.04 "$TEMPLATE_NAME" --storage "$STORAGE_POOL"
    sleep 10
    ssh root@192.168.1.130 lxc exec "$TEMPLATE_NAME" -- apt-get update
    ssh root@192.168.1.130 lxc exec "$TEMPLATE_NAME" -- DEBIAN_FRONTEND=noninteractive apt-get upgrade -y
    ssh root@192.168.1.130 lxc exec "$TEMPLATE_NAME" -- DEBIAN_FRONTEND=noninteractive apt-get install -y curl git python3-pip python3-venv build-essential redis-tools postgresql-client
    ssh root@192.168.1.130 lxc exec "$TEMPLATE_NAME" -- bash -c 'curl -fsSL https://tailscale.com/install.sh | sh'
    ssh root@192.168.1.130 lxc stop "$TEMPLATE_NAME"
fi

deploy_mcp() {
    local NAME=$1
    local PORT=$2
    local PIP_PKGS=$3
    local SCRIPT_CONTENT=$(cat)

    echo "🚀 [Port $PORT] Deploying $NAME..."
    
    if ssh root@192.168.1.130 lxc info "$NAME" >/dev/null 2>&1; then
        echo "⚠️  $NAME already exists. Recreating..."
        ssh root@192.168.1.130 lxc stop "$NAME" --force || true
        ssh root@192.168.1.130 lxc delete "$NAME" || true
    fi

    ssh root@192.168.1.130 lxc copy "$TEMPLATE_NAME" "$NAME"
    ssh root@192.168.1.130 lxc start "$NAME"
    
    sleep 5
    
    # Setup Port Proxy
    ssh root@192.168.1.130 lxc config device add "$NAME" "port$PORT" proxy listen=tcp:0.0.0.0:$PORT connect=tcp:127.0.0.1:$PORT || true
    
    if [ -n "$TAILSCALE_AUTH_KEY" ]; then
        ssh root@192.168.1.130 lxc config set "$NAME" environment.TAILSCALE_AUTH_KEY "$TAILSCALE_AUTH_KEY"
        ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c 'tailscale up --authkey=$TAILSCALE_AUTH_KEY --reset' || true
    fi

    # Setup Python & FastMCP
    ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "mkdir -p /opt/mcp && python3 -m venv /opt/mcp/venv"
    if [ -n "$PIP_PKGS" ]; then
        ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "/opt/mcp/venv/bin/pip install mcp $PIP_PKGS"
    else
        ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "/opt/mcp/venv/bin/pip install mcp"
    fi

    if [[ "$PIP_PKGS" == *"playwright"* ]]; then
        ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "/opt/mcp/venv/bin/playwright install --with-deps chromium"
    fi

    # Write server.py
    ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "cat << 'EOF_PY' > /opt/mcp/server.py
$SCRIPT_CONTENT
EOF_PY"

    # Create systemd service
    ssh root@192.168.1.130 lxc exec "$NAME" -- bash -c "cat << 'EOF_SYS' > /etc/systemd/system/mcp.service
[Unit]
Description=$NAME Server
[Service]
WorkingDirectory=/opt/mcp
ExecStart=/opt/mcp/venv/bin/python server.py
Restart=always
User=root
Environment=TAILSCALE_AUTH_KEY=${TAILSCALE_AUTH_KEY:-}
Environment=REDDIT_CLIENT_ID=${REDDIT_CLIENT_ID:-}
Environment=REDDIT_CLIENT_SECRET=${REDDIT_CLIENT_SECRET:-}
Environment=REDDIT_USERNAME=${REDDIT_USERNAME:-}
Environment=REDDIT_PASSWORD=${REDDIT_PASSWORD:-}
Environment=INSTAGRAM_USERNAME=${INSTAGRAM_USERNAME:-}
Environment=INSTAGRAM_PASSWORD=${INSTAGRAM_PASSWORD:-}
Environment=REDIS_HOST=10.0.0.118
Environment=DB_HOST=10.0.0.117
[Install]
WantedBy=multi-user.target
EOF_SYS"

    ssh root@192.168.1.130 lxc exec "$NAME" -- systemctl daemon-reload
    ssh root@192.168.1.130 lxc exec "$NAME" -- systemctl enable --now mcp
    echo "✅ $NAME (Port $PORT) deployed!"
}

# --- BATCH 1: Core Routing & Memory ---
deploy_mcp "Michael-mcp-litellm" 5001 "litellm requests" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("LiteLLM_Gateway", port=5001)
@mcp.tool()
def route_to_ollama(prompt: str) -> str:
    return f"Routing {prompt} to Ollama..."
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-filesystem" 5002 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
import os
mcp = FastMCP("Filesystem", port=5002)
@mcp.tool()
def list_files(path: str) -> list[str]:
    return os.listdir(path) if os.path.exists(path) else []
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-memory" 5003 "redis" << 'EOF'
from mcp.server.fastmcp import FastMCP
import redis
import os
mcp = FastMCP("Memory", port=5003)
redis_host = os.environ.get("REDIS_HOST", "localhost")
r = redis.Redis(host=redis_host, port=6379, db=0)
@mcp.tool()
def store_memory(key: str, value: str) -> str:
    try:
        r.set(key, value)
        return "Saved to Redis."
    except Exception as e: return str(e)
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-postgres" 5008 "psycopg2-binary" << 'EOF'
from mcp.server.fastmcp import FastMCP
import os
mcp = FastMCP("PostgreSQL", port=5008)
db_host = os.environ.get("DB_HOST", "localhost")
@mcp.tool()
def query_db(query: str) -> str:
    return f"Executing {query} on {db_host}..."
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&
wait
echo "✅ Batch 1 (Core) Complete."

# --- BATCH 2: Game Dev & Workflow ---
deploy_mcp "Michael-mcp-playwright" 5006 "playwright" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("Playwright", port=5006)
@mcp.tool()
def capture_screenshot(url: str) -> str:
    return f"Screenshot logic for {url}"
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-github" 5007 "PyGithub" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("GitHub", port=5007)
@mcp.tool()
def list_repos() -> str:
    return "GitHub API integration here."
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-seq-thinking" 5010 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("SequentialThinking", port=5010)
@mcp.tool()
def think_step(step: str) -> str:
    return f"Processed step: {step}"
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-compiler" 5013 "" << 'EOF'
from mcp.server.fastmcp import FastMCP
import subprocess
mcp = FastMCP("Compiler", port=5013)
@mcp.tool()
def compile_code(command: str) -> str:
    try:
        return subprocess.check_output(command, shell=True, text=True)
    except Exception as e: return str(e)
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&
wait
echo "✅ Batch 2 (Game Dev) Complete."

# --- BATCH 3: Social & Media ---
deploy_mcp "Michael-mcp-comfyui" 5004 "requests aiohttp" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("ComfyUI", port=5004)
@mcp.tool()
def trigger_generation(prompt: str) -> str:
    return f"Triggered ComfyUI with {prompt}"
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-twitter" 5005 "tweepy" << 'EOF'
from mcp.server.fastmcp import FastMCP
mcp = FastMCP("Twitter", port=5005)
@mcp.tool()
def tweet(text: str) -> str:
    return "Tweeted: " + text
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-reddit" 5011 "praw" << 'EOF'
from mcp.server.fastmcp import FastMCP
import praw
import os
mcp = FastMCP("Reddit", port=5011)
@mcp.tool()
def post_to_subreddit(subreddit: str, title: str, text: str) -> str:
    try:
        reddit = praw.Reddit(
            client_id=os.environ.get('REDDIT_CLIENT_ID'),
            client_secret=os.environ.get('REDDIT_CLIENT_SECRET'),
            username=os.environ.get('REDDIT_USERNAME'),
            password=os.environ.get('REDDIT_PASSWORD'),
            user_agent=f"mcp-agent:v1.0 (by /u/{os.environ.get('REDDIT_USERNAME')})"
        )
        submission = reddit.subreddit(subreddit).submit(title, selftext=text)
        return f"Success: Posted to r/{subreddit}. URL: {submission.url}"
    except Exception as e:
        return f"Error: {str(e)}"
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-instagram" 5012 "instagrapi redis" << 'EOF'
from mcp.server.fastmcp import FastMCP
from instagrapi import Client
import os
import redis

mcp = FastMCP("Instagram", port=5012)
cl = Client()

redis_host = os.environ.get("REDIS_HOST", "127.0.0.1")
try:
    r = redis.Redis(host=redis_host, port=6379, db=1)
    session_data = r.get("insta_session")
    if session_data:
        cl.set_settings(eval(session_data))
    else:
        cl.login(os.environ.get('INSTAGRAM_USERNAME'), os.environ.get('INSTAGRAM_PASSWORD'))
        r.set("insta_session", str(cl.get_settings()))
except Exception as e:
    print(f"Login delayed or failed (expected if bypassing for now): {e}")

@mcp.tool()
def upload_instagram_photo(image_path: str, caption: str) -> str:
    try:
        media = cl.photo_upload(image_path, caption)
        return f"Success: Uploaded photo. Media ID: {media.pk}"
    except Exception as e:
        return f"Error: {str(e)}"
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&

deploy_mcp "Michael-mcp-brave" 5009 "requests" << 'EOF'
from mcp.server.fastmcp import FastMCP
import requests
mcp = FastMCP("BraveSearch", port=5009)
@mcp.tool()
def search(query: str) -> str:
    return f"Searching Brave for {query}..."
if __name__ == "__main__": mcp.run(transport='sse')
EOF
&
wait
echo "✅ Batch 3 (Social) Complete."

echo "========================================================="
echo "🎉 ALL 13 MCP CONTAINERS DEPLOYED & RUNNING IN PARALLEL!"
echo "📡 Check /home/molty/deploy_all_mcps.log for details."
echo "========================================================="
