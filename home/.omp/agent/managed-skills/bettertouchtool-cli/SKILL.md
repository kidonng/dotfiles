---
name: bettertouchtool-cli
description: "Configure BetterTouchTool triggers, presets, and keyboard/mouse actions via bttcli instead of UI dialogs"
x-omp-provenance:
  generator: manage_skill
  created: 2026-12-22T19:03:53.987Z
  updated: 2026-12-24T09:03:32.013Z
  sessions:
    - 01a29ef5-7c42-75bb-857c-d3fe37250aa4
    - 01a2a738-933f-70f7-8c44-a1160d49774c
  projects:
    - /Users/kid/dotfiles
---

Use `bttcli` for trigger CRUD and preset import/export. Prefer it over UI automation.

## Authoritative JSON docs

Installed app ships current schema (often newer than website):

- `/Applications/BetterTouchTool.app/Contents/Resources/trigger-definitions.mdx`
- `/Applications/BetterTouchTool.app/Contents/Resources/action-definitions.mdx`
- `/Applications/BetterTouchTool.app/Contents/Resources/bettertouchtool.cjs`
- `/Applications/BetterTouchTool.app/Contents/Resources/DefaultTemplates/presets/*.bttpreset`

## Enable socket server

Gracefully quit BTT, set pref, relaunch:
```bash
osascript -e 'tell application "BetterTouchTool" to quit'
# wait for exit
defaults write com.hegenberg.BetterTouchTool BTTSocketServerEnabled -bool true
open -a BetterTouchTool
# wait for /tmp/com.hegenberg.BetterTouchTool.sock
```
CLI: `/Applications/BetterTouchTool.app/Contents/SharedSupport/bin/bttcli`

## Commands

```bash
B=/Applications/BetterTouchTool.app/Contents/SharedSupport/bin/bttcli
$B get_triggers
$B get_trigger uuid=<UUID>
$B add_new_trigger "json=$(jq -nc '{...}')"
$B update_trigger "uuid=<UUID>" "json=$(jq -nc '{...}')"
$B delete_trigger uuid=<UUID>
$B execute_assigned_actions_for_trigger uuid=<UUID>
$B trigger_action 'json={"BTTPredefinedActionType":49,"BTTLaunchPath":"/Applications/Safari.app"}'
$B import_preset path=/path/file.bttpreset
$B export_preset name=<preset> outputPath=/path/file.bttpreset
```

- `add_new_trigger` adds to Master preset; verify with `get_triggers` / `get_trigger`.
- `get_triggers trigger_type=0` returns pure actions; filter `get_triggers` by `BTTTriggerClass` instead.
- Input `BTTTriggerTypeDescription` lands in `BTTGestureNotes`.
- When replacing `BTTActionsToExecute` via `update_trigger`, explicitly set `BTTOrder` on each action (1, 2, ...); default 0 can run new actions before existing ones.
- `BTTBelongsToApp` in trigger exports is read-only metadata; it does not assign app scope.

## Keyboard shortcut trigger

```json
{
  "BTTTriggerType": 0,
  "BTTTriggerClass": "BTTTriggerTypeKeyboardShortcut",
  "BTTTriggerOnDown": 1,
  "BTTShortcutKeyCode": 3,
  "BTTShortcutModifierKeys": 1966080,
  "BTTShortcutAdvancedModifierKeys": "0",
  "BTTAdditionalConfiguration": "0",
  "BTTLayoutIndependentChar": "f",
  "BTTAutoAdaptToKeyboardLayout": 0,
  "BTTActionsToExecute": [{"BTTPredefinedActionType": 49, "BTTLaunchPath": "/System/Library/CoreServices/Finder.app", "BTTOrder": 1}]
}
```

- Modifier bitmask: cmd `1048576`, opt `524288`, ctrl `262144`, shift `131072`, fn `8388608`.
- Hyper combo (cmd+opt+ctrl+shift) = `1966080`.
- Normal key codes: F=3, S=1, T=17, P=35, Space=49.
- **Caps Lock Hyper Key special key code = `1004`, NOT 57.** Other specials: Vol Up/Down 1000/1001, Brightness 1002/1003, Mute 1007, Play/Pause 1016, Next 1017, Previous 1018. Key 57 stores invalid/blank shortcut and Hyper Key never activates.
- Caps Lock -> Hyper: keycode `1004`, modifiers 0, action `293` with `BTTAdditionalActionData: {"BTTActionHyperkeyExcludeShift": false}`.
- On correct Caps Lock Hyper setup, `hidutil property --get UserKeyMapping` shows `0x700000039` mapped; UI shortcut field shows `Caps Lock`.
- `BTTShortcutKeyboardType` is only used if `BTTKeyboardShortcutScope` is 1; omit/0 = works all keyboards.
- F1-F19/arrows/Home/End/PageUp-PageDown/Forward Delete/Help/Keypad Clear include Fn flag 8388608.

## Send keyboard shortcut action

Action type `264`, shortcut in `BTTShortcutToSend` as comma-separated key codes (modifiers first, sorted highest to lowest, then key code). Examples: ⌘[ = `"55,33"`, ⌘] = `"55,30"`, ⌘C = `"55,8"`.

## Mouse side buttons (Button 3/4)

Normal mouse triggers (`BTTTriggerClass: "BTTTriggerTypeNormalMouse"`) use `BTTTriggerType` = `1000 + buttonNumber`. Button 3 = `1003` (back side button), Button 4 = `1004` (forward side button). For app-only behavior use BTT's native per-app scope (next section), not IF JavaScript branching.

## Per-app triggers (native override)

App-specific triggers are app groups in `BTTPresetContent` of the preset export, e.g.:
```json
{
  "BTTAppBundleIdentifier": "com.google.antigravity",
  "BTTAppName": "Antigravity",
  "BTTAppAutoInvertIcon": 1,
  "BTTTriggers": [ /* trigger JSON objects, each with unique BTTUUID + action UUIDs */ ]
}
```
App-scoped triggers take precedence over global triggers for that app. To modify a non-master preset (e.g. `mx_master_new`), export with `includeSettings=false`, edit the JSON to add/replace the app group with freshly generated UUIDs, then re-import:
```bash
bttcli import_preset path=/tmp/mod.bttpreset replaceExisting=true
```
BTT shows a native "Import Preset?" dialog; click **Import** (desktop-level click; window-local background click on the sheet may not register). Import rewrites `BTTPresetUUID` on every export — that is normal. Back up live presets first with `btt/export.sh` or `export_preset`.

BTT MCP (`bttcli mcp --stdio`, requires temporarily enabling `BTTExternalMCPServerEnabled` + `BTTExternalMCPServerPort` and restarting BTT) offers `create_new_btt_trigger_from_json` with `app_bundle_identifier` and `manage_trigger_actions`, but `create_new_btt_trigger_from_json` imports only into the master preset (`Default`); do not use it to target `mx_master_new`. Restore MCP prefs when done.

## IF JavaScript action (for non-native branching only)

Action `431` uses `BTTAdditionalActionData.BTTScriptString` (NOT `BTTAppleScriptString`):
```json
{
  "BTTPredefinedActionType": 431,
  "BTTAdditionalActionData": {
    "BTTScriptType": 3,
    "BTTScriptFunctionToCall": "isTargetApp",
    "BTTScriptString": "async function isTargetApp() { const a = await get_string_variable({variable_name: 'BTTActiveAppBundleIdentifier'}); return a === 'com.google.antigravity'; }"
  },
  "BTTOrder": 1
}
```
Use `431` IF JavaScript + `333` ELSE + `334` END IF only when native per-app scope or existing native actions cannot express the rule.

## App launcher toggle: native IF sequence (recommended)

Fully native app switch/toggle with no shell script and no delay:

- True (target is already frontmost): `177` Show/Hide Specific Application -> hides it
- False: `49` Launch Application -> switches to running app, reopens/creates a window if it has none, no duplicate window

Sequence (set `BTTOrder` 1..5):
1. `431` IF JavaScript True
2. `177` Show/Hide Specific Application (true branch)
3. `333` ELSE
4. `49` Launch Application (false branch)
5. `334` END IF

IF action JSON:
```json
{
  "BTTPredefinedActionType": 431,
  "BTTPredefinedActionName": "IF JavaScript True",
  "BTTAdditionalActionData": {
    "BTTScriptType": 3,
    "BTTScriptFunctionToCall": "isTargetActive",
    "BTTScriptString": "async function isTargetActive() { const a = await get_string_variable({variable_name: 'BTTActiveAppBundleIdentifier'}); return a === 'com.apple.finder'; }"
  },
  "BTTOrder": 1
}
```

Show/Hide action:
```json
{
  "BTTPredefinedActionType": 177,
  "BTTAppToShowOrHide": "com.apple.finder",
  "BTTShowHideAppConfig": "{\"BTTShowHideSpecificAppMoveToSpace\":\"BTTShowHideSpecificAppHiddenToCurrentSpace\",\"BTTShowHideSpecificAppOnlyShow\":false,\"BTTShowHideSpecificAppOnlyHide\":false,\"BTTShowHideSpecificAffectedWindow\":\"BTTShowHideSpecificAppAffectAllWindows\",\"BTTShowHideSpecificMinimizeInstead\":false,\"BTTShowHideSpecificAppRegex\":\"\",\"BTTShowHideSpecificAppOnlyTreatActiveAsVisible\":true,\"BTTShowHideSpecificAppOnlyIfRunning\":false,\"BTTShowHideSpecificAppCMDN\":false,\"BTTShowHideSpecificAppMoveToCurrentSpace\":false,\"BTTShowHideSpecificAppMoveAllToCurrentSpace\":false}",
  "BTTOrder": 2
}
```

Launch action:
```json
{"BTTPredefinedActionType": 49, "BTTLaunchPath": "/System/Library/CoreServices/Finder.app", "BTTOrder": 4}
```

- Bundle ids/paths: Finder `com.apple.finder` `/System/Library/CoreServices/Finder.app`; Safari `com.apple.Safari` `/Applications/Safari.app`; Tern `so.stencil.tern` `/Applications/Tern.app`; Antigravity `com.google.antigravity` `/Applications/Antigravity.app`; Activity Monitor `com.apple.ActivityMonitor` `/System/Applications/Utilities/Activity Monitor.app`.
- `BTTActiveAppBundleIdentifier` accessible in Core JS via `await get_string_variable({variable_name: 'BTTActiveAppBundleIdentifier'})`.
- Test: `bttcli execute_assigned_actions_for_trigger uuid=<uuid>`; window count `osascript -e 'tell application "System Events" to tell process "Finder" to count windows'`, frontmost via System Events. Verified: 0-window app -> opens 1 window + front; repeat -> hides; repeat -> shows existing 1 window.
- Show/Hide alone (177) without Launch does not create a window when a running app has zero windows. Launch Application (49) natively handles switch + reopen.
- Avoid shell + sleep fallback; only use if additional non-native logic is unavoidable.
