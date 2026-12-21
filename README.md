# hive-scanner

Bee Swarm Simulator hive renderer for Roblox executors.
No webhook or nickname is stored in the script; the loader passes them in.

## Usage

Own hive:

```lua
getgenv().HIVE_WEBHOOK = "https://discord.com/api/webhooks/..."
loadstring(game:HttpGet("https://raw.githubusercontent.com/vmsize/hive-scanner/main/hive_list_webhook.luau"))()
```

Another server player's hive (nickname or display name):

```lua
getgenv().HIVE_WEBHOOK = "https://discord.com/api/webhooks/..."
getgenv().HIVE_TARGET = "SomePlayer"
loadstring(game:HttpGet("https://raw.githubusercontent.com/vmsize/hive-scanner/main/hive_list_webhook.luau"))()
```

The script renders the chosen hive as a PNG (honeycomb cells, bee faces,
levels, beequips, gifted stars) plus a right-hand list of bee types with
counts, and posts the image to the webhook.
