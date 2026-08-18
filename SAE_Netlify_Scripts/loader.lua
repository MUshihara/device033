-- SAE device033 starter loader

task.wait(2)

loadstring(game:HttpGet(
    "https://raw.githubusercontent.com/MUshihara/device033/main/SAE_Netlify_Scripts/main.lua?t="
    .. tostring(os.time())
))()
