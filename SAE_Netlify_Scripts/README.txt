SAE NETLIFY SCRIPT FOLDER
=========================

Upload THIS WHOLE FOLDER to Netlify.

FILES
-----
optimizer.lua
  Extreme Compat Optimizer V2.1 — No White Screen.

autosell.lua
  StealAnEgg 90Pet / 150M / 10B AutoManager V8.4 Automatic.

autohatch.lua
  AutoPlace + AutoHatch Manager V1.3 RAMSafe / EventCache / FastTween.

autosteal.lua
  V5 Patch 3j Walking-Only Stable controller.
  Snapshot authority + normal Humanoid:MoveTo / Pathfinding only.

autorejoin.lua
  Empty placeholder. Paste your auto-rejoin code here later.

main.lua
  Optional master loader. After Netlify deploys the folder, replace:
      https://YOUR-SITE-NAME.netlify.app
  with your real Netlify URL.

EXAMPLE DIRECT LOAD
-------------------
loadstring(game:HttpGet("https://YOUR-SITE-NAME.netlify.app/optimizer.lua"))()

MASTER LOAD
-----------
loadstring(game:HttpGet("https://YOUR-SITE-NAME.netlify.app/main.lua"))()

NOTE
----
The uploaded V5.1 file with GC integrity bypass / correction suppression /
segmented CFrame movement was NOT copied into autosteal.lua. The packaged
autosteal.lua is the walking-only Patch 3j version instead.
