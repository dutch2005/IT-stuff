import os
import requests
import json
from dotenv import load_dotenv

load_dotenv()

key = os.getenv("6463BV11_KEY")
secret = os.getenv("6464BV11_SECRET")
url = "https://192.168.1.1/api/interfaces/overview/get"

# Basic auth: key as username, secret as password
response = requests.get(url, auth=(key, secret), verify=False)

if response.status_code == 200:
    data = response.json()
    print(json.dumps(data, indent=2))
else:
    print(f"Error: {response.status_code}")
    print(response.text)
