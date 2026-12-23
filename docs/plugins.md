# Plugins

Some headphones change their behaviour when their phone app sends them a setting over a vendor protocol: which codecs they
offer, noise cancelling, and so on. A Mac has no such app. Blue Bloom can send those bytes instead.

A plugin is a file with commands for some headphones: JSON text under the extension `.bbplugin`. Open the file (double-click
it in Finder), or choose it in **Settings › Plugins** (**Install Plugin…**, or drop the file there); Blue Bloom shows what the
plugin says about itself and what it would do, and asks. Then switch it on for the headphones it is meant for: opening a file
made for the headphones in use offers that in the same step. A file ending in `.json` is taken as well. A newer file with the same `id` replaces the installed
plugin. Commands you only need for yourself can be written by hand in the same place, and **Export…** turns them into a
plugin file.

A plugin holds data only. Nothing in it is run as code: a command is a list of steps (send bytes, wait, expect an answer),
with no branches, loops or variables. Blue Bloom does not know what the bytes mean; it sends them as written and writes what
the headphones answer to its log. A command that fails never stands in the way of the connection.

## The file

Any text editor opens a `.bbplugin` file; it is JSON.

```json
{
  "format": 2,
  "minAppVersion": "1.2.0",
  "id": "com.example.freebuds-sound-quality",
  "version": "1.0.0",
  "name": { "en": "FreeBuds: prioritise sound quality", "zh-Hans": "FreeBuds：音质优先" },
  "description": "Makes the earbuds offer LDAC.",
  "author": "someone",
  "homepage": "https://example.com",
  "match": [{ "vendorId": "0x1234", "productId": "0x0001" }, { "name": "*FreeBuds*" }],
  "transport": { "type": "rfcomm", "service": "spp" },
  "commands": [
    {
      "name": "Prioritise sound quality",
      "trigger": "beforeCodecSelection",
      "when": { "codecNotOffered": "LDAC" },
      "steps": [
        { "send": "5A 00 06 00 2B A2 01 01 01 B5 EF" },
        { "expect": "5A ?? ?? 00 2B A2 *", "timeout": 1, "onFail": "continue" },
        { "wait": 0.5 }
      ],
      "then": "rereadCodecs",
      "success": { "codecOffered": "LDAC" },
      "retry": { "times": 1, "interval": 1 }
    }
  ]
}
```

| Key             | Meaning                                                                                                    |
| --------------- | ---------------------------------------------------------------------------------------------------------- |
| `format`        | `2` or `3`. Required. Format 3 adds frame templates, controls and more for commands (see *Format 3* below); a file that uses any of it must say `3`. |
| `requires`      | Format 3: the capabilities the file needs (see *Capabilities*). A version of Blue Bloom that does not know one refuses the file with that name as the reason. |
| `id`            | Tells a new version of a plugin from another plugin. Letters, digits, dots, dashes, underscores; reverse-DNS style. Required. |
| `version`       | The plugin's own version. Required.                                                                        |
| `minAppVersion` | The oldest Blue Bloom that may install it.                                                                 |
| `name`          | Required. Text, or a map of texts by BCP-47 language tag (`{ "en": "…", "zh-Hans": "…", "ja": "…" }`) matched automatically with fallback (exact tag → base language → `en` → first entry). All six user-visible text fields support this: `name`, `description`, `commands[*].name`, `controls[*].name`, `controls[*].options[*].label`, and `controls[*].confirm`. |
| `description`, `author`, `homepage` | Shown when the plugin is installed.                                                    |
| `match`         | Which headphones the plugin is for: a list of rules, one of which must fit. In a rule every part must fit: `vendorId` and `productId` (from the headphones' Bluetooth Device ID record; Export Diagnostics shows them) and `name` (`*` for any run of characters, `?` for one, case ignored). Many headphones report a chip maker's generic IDs, so give a `name` rule too. Switching a plugin on for headphones that fit no rule asks first. |
| `transport`     | Where commands are sent unless a command has its own: `type` is `"rfcomm"`; `service` is `"spp"` (Serial Port, the default), a 16-bit UUID like `"0x1101"` or a 128-bit UUID; `channel`, an RFCOMM channel number from 1 to 30, only together with the `service` on it: a file with a bare `channel` (no `service`) is refused. Without a `channel` the service's channel is looked up on each connection; prefer that, as channel numbers differ between models and connections. |
| `commands`      | 1 to 64 commands. Required in format 2; in format 3 a plugin may have only `controls`.                    |
| `frames`        | Format 3: up to 8 frame templates by name, see *Frame templates*.                                          |
| `controls`      | Format 3: up to 32 controls shown in the menu, see *Controls*.                                             |

### A command

| Key         | Meaning                                                                                                       |
| ----------- | ------------------------------------------------------------------------------------------------------------- |
| `trigger`   | When it runs, see below. Required.                                                                            |
| `steps`     | 1 to 32 steps, at least one of them a `send`. Required.                                                       |
| `name`      | Required for a button.                                                                                        |
| `icon`      | For a button: an SF Symbol name.                                                                              |
| `group`     | For a button: buttons with the same group are shown on a line of their own, as alternatives.                  |
| `transport` | Its own transport.                                                                                            |
| `provides`  | What the command sets on the headphones, as a key of your choosing (`"huawei.sound-mode"`). See *Several plugins* below. |
| `when`      | A condition. The command is skipped unless it holds when its moment comes.                                    |
| `then`      | Only for `beforeCodecSelection`: `"rereadCodecs"` (default) asks for the codecs again on the same link, `"reconnect"` drops the link and connects again first, `"none"` when the command does not change the codecs. |
| `success`   | A condition that must hold once the command has run (and, for `beforeCodecSelection`, once the codecs have been read again). |
| `retry`     | `times` (1 to 3) and `interval` in seconds (0.5 to 10, default 1): a failed run is repeated. Format 3: `backoff` (1 to 4) makes each wait that many times longer than the last, ±20 %, at most 10 s. A refusal (`nack`) is not retried. |
| `set`       | Format 3, instead of `steps`: `{ "control": "<id>", "value": <value>, "wait": <seconds> }` writes a control of the same plugin, the way the menu does, then waits (optional, up to 10 s). The control's state follows what came of it. |
| `importance`| Format 3: `"critical"` or `"optional"` (default). See *When automatic commands fail*. At most 4 critical commands per plugin; a button is never critical. |
| `order`     | Format 3: among the plugin's commands for the same moment, lower runs first (−1000 to 1000, default 0; equal ones as written). |
| `delay`     | Format 3: seconds to wait before running (0 to 5).                                                            |

### Triggers

A command needs a link to the headphones, so nothing can run after a disconnection.

| `trigger`              | Runs                                                                                              |
| ---------------------- | ------------------------------------------------------------------------------------------------- |
| `button`               | When its button in the menu is clicked. Also works on headphones connected through macOS.          |
| `beforeCodecSelection` | Each time Blue Bloom connects the headphones, after it has read their codecs and before it chooses one. |
| `codecSelected`        | Once the headphones have accepted the codec.                                                      |
| `streamStart`          | Each time the stream starts.                                                                      |
| `streamPause`          | When the stream stops for silence or a pause.                                                     |
| `beforeDisconnect`     | Before Blue Bloom gives the headphones up of its own accord. Gets 1.5 s.                          |
| `systemConnected`      | When the headphones turn out to be connected through macOS and stay there.                        |
| `appEnabled`           | When Blue Bloom is switched on.                                                                   |
| `appDisabling`         | Before Blue Bloom is switched off. Gets 1.5 s.                                                    |
| `appQuitting`          | Before Blue Bloom quits. Gets 1.5 s.                                                              |
| `wake`                 | A few seconds after the Mac wakes.                                                                |
| `linkReady`            | Format 3. Once the headphones can be talked to, whoever has their audio: after `codecSelected` when Blue Bloom has them, with `systemConnected` when macOS has them. Controls are read here. |
| `reconnected`          | Format 3. With `linkReady`, when the same headphones come back after their link was lost earlier while Blue Bloom ran. |

The last four are about Blue Bloom as a whole: they run for every pair of headphones that has such a command switched on
and is connected at that moment.

Some of these moments come together, and Blue Bloom keeps them apart:

- Switching Blue Bloom off, or quitting it, also gives the headphones up. The commands for `appDisabling` or `appQuitting`
  and those for `beforeDisconnect` run as one round with one limit of 1.5 s, and a command that is in both runs once.
- Switching Blue Bloom on, and the Mac waking, are followed by a connection. While it is being set up, commands for
  `appEnabled` and `wake` wait for it (20 s at most) and then go over its link. One that would do what a
  `beforeCodecSelection` command of that connection has just done is not run again.
- Commands for one pair of headphones never run at the same time: they queue.

### Steps

| Step                                                   | Does                                                                              |
| ------------------------------------------------------ | --------------------------------------------------------------------------------- |
| `{ "send": "5A 00 06" }`                               | Sends the bytes: hexadecimal, 1 to 1024 of them.                                  |
| `{ "wait": 1 }`                                        | Waits, up to 10 seconds.                                                          |
| `{ "expect": "5A ?? * 01", "timeout": 1, "onFail": "stop" }` | Waits up to `timeout` seconds (default 1, at most 10) for an answer. `??` is any one byte, `*` any run of bytes. The pattern matches when the bytes received since the last `send` contain it anywhere. `onFail` is `"stop"` (default: the command fails) or `"continue"`. Format 3: `"nack": "<pattern>"` is an answer that means the headphones refused; the step then fails at once. |
| `{ "send": { "frame": "hw", "body": "2B A2 01 01 01" } }` | Format 3: the body put into a frame template, with its length and checksum filled in. |

The waits and timeouts of one command may add up to 20 seconds.

### Conditions

`when` and `success` are objects in which every part must hold:

| Key               | Holds when                                              |
| ----------------- | ------------------------------------------------------- |
| `codecOffered`    | The headphones declare this codec (`"LDAC"`, `"aptX HD"`, …; case, spaces and dashes are ignored). |
| `codecNotOffered` | They do not.                                            |
| `codecInUse`      | The stream uses this codec.                             |
| `codecNotInUse`   | It does not.                                            |
| `connection`      | `"blueBloom"` or `"macOS"`: who has the headphones' audio. |

### How a command went

| Outcome   | Means                                                                                             |
| --------- | ------------------------------------------------------------------------------------------------- |
| `ok`      | An expected answer came, or its `success` condition holds.                                        |
| `sent`    | The bytes were handed to the headphones; the command says nothing about what should come of it.   |
| `failed`  | The channel did not open, an expected answer did not come, or `success` does not hold.            |
| `not run` | Its `when` condition did not hold, or the headphones were not connected.                          |

A failure has a reason, which diagnostics and the settings show: `notConnected`, `serviceMissing` (no channel for the
service), `channelRefused` (the channel is held, by macOS or the phone app), `channelClosed`, `openTimeout`, `writeFailed`
(also a frame larger than the channel carries: it is not sent), `noReply`, `nack`, `parseMismatch` (an answer came but its
value could not be read), `successNotMet`, `budgetExceeded`, `pluginInvalid`, `permission`, `busy` (waited more than 10 s
behind other operations).

The log has every byte sent and received; Export Diagnostics lists the last outcome of each command. Blue Bloom also keeps
the last 200 frames sent and received per pair of headphones (96 bytes of each), with how each command went.

### Several plugins

Any number of plugins can be on for the same headphones. Their commands run in the order of the plugin list in Settings
(your own commands first), which the arrows in the list change.

- **The same setting.** Two plugins that set the same thing would undo each other, and nobody would notice. Give each
  command that sets something a `provides` key, and use the key other plugins for that setting use: a vendor prefix and the
  setting, like `huawei.sound-mode`. Commands of one plugin may share a key, as the alternatives of one setting do (a
  command on connecting and two buttons). Between plugins, the key belongs to the one earlier in the list: the other's
  commands with that key are left out, buttons included, and Settings says so under the plugin.
- **The same bytes.** A command that would do exactly what an earlier one does at the same moment (the same steps to the
  same place) is left out, since it would only repeat it. Buttons are kept.
- **The same `id`.** There is one plugin per `id`: installing another replaces it, after asking.

Export Diagnostics lists the commands that were left out and why.

### Compatibility

Keys that Blue Bloom does not know are ignored, so later versions can add to the format. A trigger, step, condition or
transport type it does not know makes it refuse the whole plugin, since half of a plugin must never run. Set `minAppVersion`
when a plugin uses something that came later.

`format` is the big step: a version of Blue Bloom refuses a format newer than it reads (this one reads 2 and 3), and a
format 2 file with `requires`, `frames` or `controls` is refused, since a version that reads only format 2 would leave
them out without a word. `requires` is the small step: name every capability the file uses, and a version that lacks one
refuses the file saying which. Installed files that cannot be read (damaged, or for a later Blue Bloom) stay installed and
are listed with the reason, instead of disappearing.

## Format 3

### Frame templates

Many vendor protocols wrap each message in the same frame: a start byte, a length, the message, a checksum. A template
writes the frame once; Blue Bloom fills in the length and the checksum, so nobody computes a CRC by hand.

```json
"frames": {
  "hw": {
    "layout": "5A {len:u16be} 00 {body} {crc:crc16-xmodem}",
    "len": { "covers": "rest", "adjust": 0 },
    "crc": { "from": 0 }
  }
}
```

`layout` is text, or a list of texts joined with spaces: hexadecimal bytes and placeholders.

| Placeholder        | In        | Becomes                                                                                     |
| ------------------ | --------- | ------------------------------------------------------------------------------------------- |
| `{body}`           | layout    | The message (exactly once).                                                                 |
| `{len:<type>}`     | layout    | The length, as `u8`, `u16le`, `u16be`, `u32le` or `u32be`. `len.covers`: `"rest"` (default) counts from after the length up to the checksum (or the end), `"body"` the body only, `"all"` the whole frame but the checksum; plus `len.adjust` (−255 to 255). |
| `{crc:<checksum>}` | layout    | The checksum of the bytes from `crc.from` (default 0, the first byte) up to the checksum.    |
| `{seq:u8}`         | both      | A number that counts up with every frame that has one, per connection.                     |
| `{value}`          | body      | A slider's or stepper's value, encoded (see *Controls*).                                    |
| `{bytes}`          | body      | The `bytes` of a toggle's or choice's option.                                              |

At most 8 placeholders per template and 8 templates. Checksums: `sum8` (sum of the bytes), `xor8`, `crc8` (polynomial
0x07, CRC-8/SMBUS), `crc16-xmodem`, `crc16-ccitt-false`, `crc16-modbus`, `crc32` (as zlib). 16- and 32-bit checksums are
written most significant byte first, except `crc16-modbus` and `crc32`, which are written least significant byte first as
those protocols do. There are no expressions: only these.

With the template above, the HUAWEI body `2B A2 01 01 01` becomes `5A 00 06 00 2B A2 01 01 01 B5 EF`, the frame their
phone app sends.

### Controls

A control is a setting of the headphones shown in the menu with its state: what Blue Bloom knows of it.

```json
"controls": [
  {
    "id": "anc",
    "type": "choice",
    "name": { "en": "Noise control" },
    "provides": "vendor.anc",
    "options": [
      { "value": "off", "label": { "en": "Off" }, "bytes": "00" },
      { "value": "on", "label": { "en": "On" }, "bytes": "01" },
      { "value": "aware", "label": { "en": "Awareness" }, "bytes": "02" }
    ],
    "set": { "frame": "hw", "body": "2B 04 01 01 {bytes}", "ack": { "match": "5A ?? ?? 00 2B 04 *", "nack": "5A ?? ?? 00 2B 04 7F *", "timeout": 1 } },
    "query": { "frame": "hw", "body": "2B 2A 01 00", "reply": { "match": "5A ?? ?? 00 2B 2A *", "timeout": 1, "field": { "offset": 8, "type": "u8" } } },
    "readback": "afterSet",
    "onConnect": "query"
  },
  {
    "id": "level", "type": "slider", "name": "Awareness level",
    "min": 0, "max": 10, "step": 1, "unit": "",
    "encode": { "type": "u8", "scale": 1, "offset": 0 },
    "set": { "frame": "hw", "body": "2B 06 01 01 {value}" },
    "sync": "writeOnly", "remember": "none"
  },
  {
    "id": "reset", "type": "action", "name": "Reset",
    "confirm": "The earbuds disconnect and forget their pairings.",
    "steps": [{ "send": { "frame": "hw", "body": "01 0D 01 00" } }, { "wait": 0.5 }]
  }
]
```

| Key          | Meaning                                                                                                   |
| ------------ | --------------------------------------------------------------------------------------------------------- |
| `id`         | Unique in the plugin; letters, digits, dots, dashes, underscores. Required.                               |
| `type`       | `toggle`, `choice`, `slider`, `stepper` or `action`. Required.                                            |
| `name`       | Required (text or language map). `icon` (an SF Symbol), `provides` and `transport` as for commands.       |
| `options`    | Choice: 2 to 16 options, each with a `value` (what commands and the state name it), `bytes` (what `{bytes}` becomes) and a `label` (text or language map). Toggle: two options valued `"off"` and `"on"`, or simply `"on": "01", "off": "00"`. |
| `min`, `max`, `step`, `unit` | Slider and stepper: at most 200 steps from `min` to `max`.                               |
| `encode`     | Slider and stepper: `type` (`u8`, `i8`, `u16le`, `u16be`, `i16le`, `i16be`, `u32le`, `u32be`), then the value is clamped to `min`…`max`, put on a step, and written as `round(value × scale + offset)` (`scale` default 1, `offset` default 0), unless `map` has bytes for it: `{ "-6": "F4" }`. Every step must fit; this is checked when the file is read. |
| `set`        | How a value is written: `frame` (a template name, optional), `body` (with `{bytes}` for a toggle or choice, `{value}` for a slider or stepper), and an optional `ack`: `match` (the answer that confirms it), `nack` (the one that refuses it), `timeout`. |
| `query`      | How the value is read: `frame`, `body`, and `reply`: `match`, `timeout`, `nack`, `field`. |
| `field`      | Where the value is in the reply: `offset` from the first byte the `match` pattern matched (negative: from the end of what was received, −1 is the last byte; −1024 to 1024), `type`, then `mask` and `shift` (to the right), then `map` (`{ "1": "quality" }`, from the number as decimal text to a value), or for a number `scale` and `valueOffset` (value = number × scale + valueOffset). A choice without a `map` takes the option whose `bytes` are that number. |
| `sync`       | `"query"` (the default when there is a `query`) or `"writeOnly"`.                                         |
| `readback`   | `"afterSet"`: read the value again after writing it. A different answer is shown as an error.             |
| `remember`   | `"none"` (default): after a reconnection the value is unknown. `"device"`: the headphones keep it; the last value is shown as assumed, not sent again. |
| `onConnect`  | `"query"` (the default with a `query`), `"restore"` (send the last value again, for headphones that forget it) or `"nothing"`. |
| `refreshControls` | Up to 16 IDs of other controls in the same plugin (no self-reference). After a write or action succeeds while connected, each listed control that has a `query` is queued to be read once so coupled settings stay in sync. |
| `steps`, `confirm` | Action: its steps, and a question (text or language map) asked before they run.                      |

### What Blue Bloom knows of a control

| State      | Means                                                                                              |
| ---------- | -------------------------------------------------------------------------------------------------- |
| unknown    | Nothing: before it was read, after a reconnection (unless the headphones remember it), after a write that got no answer. |
| confirmed  | The headphones said so: an `ack`, or the answer to a `query`. Only bytes from the headphones confirm. |
| assumed    | Sent without an answer to confirm it, or kept from before (`remember: "device"`).                 |

Besides, a control may be writing a value (shown while it goes) or being read, and may show its last error. A write the
headphones refuse (`nack`) or that never went out goes back to what was known before. A write whose answer did not come
makes the value unknown, since the headphones may have done it all the same; a control with a `query` is then read again.
When the link is lost, everything waiting is dropped and the values become unknown, without an error.

Writes of one control are gathered: Blue Bloom sends the latest value 150 ms after it was chosen, and at most every 150 ms,
so dragging a slider sends a few writes, the last one with the final value. Operations of one pair of headphones go one at a
time: critical automatic commands first, then what you chose, then optional automatic commands, then reads; at most 10
frames a second. One that waits more than 10 s is dropped (`busy`).

### When automatic commands fail

Failures of automatic commands (everything but buttons and what you choose in the menu) are counted per headphones,
plugin and command on each connection. The first failure is shown; the same one is not shown again within 30 minutes. A
`critical` command whose retries ran out does not run again by itself on that connection: retry it by hand, or it runs on
the next connection. `optional` failures only show in the details.

### Capabilities

`controls`, `frames`, `toggle`, `choice`, `slider`, `stepper`, `action`, `query`, `sequence`, `nack`, `importance`,
`backoff`, `linkReady`, `reconnected`, and `checksum.<name>` for each checksum (`checksum.crc16-xmodem`, …).
`bluebloom plugin` warns about a capability the file uses but does not list.

### Limits

Frames larger than the channel carries in one packet are refused, not sent. Plugins may not send to the hands-free,
headset, AVRCP or A2DP services (UUIDs 0x111E, 0x111F, 0x1108, 0x1112, 0x110E, 0x110C, 0x110D, 0x110A, 0x110B), which
macOS and Blue Bloom manage. Patterns are wildcards (`??`, `*`), never regular expressions.

## Writing a plugin

- `bluebloom plugin file.bbplugin` checks a file the way the app does and lists its commands and controls, with the bytes
  each value of a control is written as: compare them with frames captured from the phone app.
- `bluebloom send <address|name> spp:5A0006…` sends bytes once to connected headphones and logs the answer.
- When commands run, the log first lists the RFCOMM services the headphones have and their channels.

## A word of caution

A command can change settings of the headphones that Blue Bloom cannot show or undo. Only install plugins from a source you
trust.

## Examples

Examples are in [`docs/plugins`](plugins):

- [`docs/plugins/huawei-freebuds-sound-quality.bbplugin`](plugins/huawei-freebuds-sound-quality.bbplugin) — switches audio priority with `beforeCodecSelection` so the earbuds offer LDAC, using a CRC-16/XMODEM frame template and a menu `choice` control.
- [`docs/plugins/focal-bathys.bbplugin`](plugins/focal-bathys.bbplugin) — bidirectional GAIA v2 controls (`choice`, `toggle`, 5-band `slider` EQ, and `action`), `query` readbacks on connect, `nack` handling, and `refreshControls` to keep coupled ANC settings in sync.
- [`docs/plugins/nothing-headphone-1-pro.bbplugin`](plugins/nothing-headphone-1-pro.bbplugin) — noise control, EQ presets, low latency, wear detection and the LDAC setting over the Nothing X protocol, using a CRC-16/MODBUS frame template with `{seq:u8}`, `query` readbacks and a fixed `channel`, as the service's channel is not found by lookup.
- [`docs/plugins/nothing-headphone-1.bbplugin`](plugins/nothing-headphone-1.bbplugin) — the same for the Headphone (1), with bass enhance (two bytes read as one `u16le` value).
