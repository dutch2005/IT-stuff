import json

with open("comfyui_setup_v10.ipynb", "r") as f:
    notebook = json.load(f)

# The transfer cell is index 2
source_lines = notebook["cells"][2]["source"]
new_source = []
for line in source_lines:
    if "wget" in line and "LOCAL_TAILSCALE_URL" in line:
        line = line.replace('wget', 'ALL_PROXY=socks5://localhost:1055 wget')
    new_source.append(line)
    
notebook["cells"][2]["source"] = new_source

with open("comfyui_setup_v11.ipynb", "w") as f:
    json.dump(notebook, f, indent=2)
