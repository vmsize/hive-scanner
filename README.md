# hive-scanner

Bee Swarm Simulator hive renderer for Roblox executors.
The webhook is not stored in the script; the loader passes it in.

## Usage

```lua
getgenv().HIVE_WEBHOOK = "https://discord.com/api/webhooks/..."
loadstring(game:HttpGet("https://raw.githubusercontent.com/vmsize/hive-scanner/main/hive_list_webhook.luau"))()
```

The script renders your hive as a PNG (honeycomb cells, bee faces, levels,
beequips, gifted stars) plus a right-hand list of bee types with counts,
and posts the image to the webhook.
