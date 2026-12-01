# kindle-als-curve

Make the Kindle's auto-brightness behave the way a front-lit e-ink screen needs:
**brightest in the dark, off in daylight** — the opposite of the stock curve.

It does not run a daemon. It replaces the lux → brightness table inside the stock power daemon
(`powerd`), so the native auto-brightness keeps doing the work — sensor interrupts, debounce and
fades included — in the Kindle UI and in KOReader alike. Adjust the brightness by hand in some
light and the Kindle remembers it for that light, as it always did; the difference is that it is
no longer forced back into "brighter room, brighter light".

Requires a jailbroken Kindle with an ambient light sensor and a root shell.
**Tested on one device only**: Paperwhite 12th gen Signature Edition, firmware 5.20.1.0.2,
KOReader 2026.07. Use at your own risk.

[中文说明](#中文说明)

## Why

A front-lit e-ink screen is reflective. In the dark the frontlight is the only light source; the
brighter the room, the less it adds, and in daylight even full power is a percent or two of what
the screen reflects. The stock curve does the reverse and only switches off above 4500 lux:

| lux | 0–15 | 15–40 | 40–70 | 70–150 | 150–300 | 300–600 | 600–900 | 900–1500 | 1500–4500 | 4500+ |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| stock level | 9 | 10 | 11 | 13 | 15 | 16 | 19 | 21 | 18 | 0 |

The default curve here ([`device/curve.conf`](device/curve.conf), edit to taste):

| lux | 0–15 | 15–90 | 90–160 | 160–250 | 250–400 | 400–700 | 700–1200 | 1200–2500 | 2500–5000 | 5000+ |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| level | 10 | 10 | 9 | 8 | 6 | 4 | 3 | 2 | 1 | 0 |

## Install

Get a root SSH session on the Kindle (KOReader's SSH server, port 2222), then from a computer:

```sh
./deploy.sh <kindle-ip> 2222 apply
```

This copies the script to `/mnt/us/alscurve/`, the plugin to KOReader's `plugins/` (if KOReader is
installed), installs the curve and turns auto-brightness on. The stock table is saved to
`/mnt/us/alscurve/backup/stock.bin` the first time. Restart KOReader to load the plugin.

Installing a table restarts `powerd`: the frontlight blinks and it takes about six seconds.

## Use

Nothing to do day to day. If it is too bright or too dim somewhere, change the brightness: the
Kindle stores that level for the current light range (one of ten buckets) and keeps it across
reboots.

KOReader menu → settings (gear) → Screen → **自动亮度曲线** (the plugin's labels are in Chinese):

| Item | What it does |
| --- | --- |
| 原生自动亮度 | stock auto-brightness on/off |
| 暗处缓慢再降低 | nightlight: in the darkest bucket, fade about 25% lower over about 30 minutes |
| 查看当前曲线与读数 | current lux, level and table; marks buckets you retuned |
| 把手动调整并入曲线 | *learn*: write retuned buckets into `curve.conf` and let neighbours follow (half the change one bucket away, a quarter two away) |
| 重新应用 curve.conf | apply `/mnt/us/alscurve/curve.conf` after editing it |
| 重置为默认曲线 | drop everything learned |
| 恢复原厂曲线 | put the stock table back |

The same from a shell:

```sh
sh /mnt/us/alscurve/alscurve.sh status | apply | learn | reset | restore | on | off | nl-on | nl-off | watch
```

The plugin also keeps KOReader in step with the stock auto-brightness (KOReader otherwise works
from a stale cached level and, on wake-up, writes it back — which the Kindle then learns).
The plugin is optional; the script works on its own.

## Uninstall

```sh
sh /mnt/us/alscurve/alscurve.sh restore
rm -r /mnt/us/alscurve /mnt/us/koreader/plugins/alscurve.koplugin
```

## Things to know

- Only verified on the device above. Other Kindles with a light sensor (Oasis, Voyage, Scribe,
  PW5 Signature) may keep the table elsewhere or in another format; read
  [docs/how-it-works.md](docs/how-it-works.md) first. On a device without
  `/var/local/system/cafl_als_conf.bin`, do not run `apply`.
- With auto-brightness on, the Kindle treats **every** manual level as "this is what I want in
  this light" — including switching the light off (stored as 0). Set it again and it relearns.
- Do not `restart powerd` yourself while auto-brightness is on: it sets the level before the
  frontlight is initialised and the light stays off. Toggling auto-brightness off and on fixes
  it; the script does this in the right order.
- If a firmware update brings the stock curve back, run `apply` again.

## How it works

The table format, how `powerd` picks a bucket and learns, and the pitfalls are in
[docs/how-it-works.md](docs/how-it-works.md). None of it is documented by Amazon; it was
reverse-engineered from `powerd`.

## Development

```sh
sh device/alscurve.sh build /tmp/table.bin               # build a table from curve.conf, print it
sh device/alscurve.sh simulate "10 7 9 8 6 4 3 2 1 0"    # what `learn` would do with these live levels
lua tests/plugin_mock_test.lua                           # plugin hooks against mocked KOReader modules
```

## Related

- [classicui.koplugin](https://github.com/ManXiangTAS/classicui.koplugin) has an adaptive
  frontlight with the same "dimmer when brighter" direction, implemented inside KOReader.
- [kindle-auto-brightness-bridge](https://github.com/alexferrari88/kindle-auto-brightness-bridge)
  syncs KOReader's displayed level with the stock auto-brightness without changing the curve.

---

## 中文说明

让 Kindle 的自动亮度符合前光墨水屏的实际需要：**暗处最亮，日光下关灯**，和原厂曲线相反。

不跑常驻进程。它替换的是系统电源守护进程 `powerd` 里那张「环境光 → 亮度」表，所以干活的仍是原生
自动亮度（光感中断、防抖、渐变都是系统自带的），原生界面和 KOReader 里都生效。在某个环境下手动调
一次亮度，系统会像以前一样记住——区别是它不会再被强行拉回「越亮越亮」。

需要已越狱、带光感的 Kindle 和 root shell。**只在一台设备上验证过**：Paperwhite 12 代签名版，
固件 5.20.1.0.2，KOReader 2026.07。风险自负。

### 为什么

前光墨水屏是反射屏：黑暗里前光是唯一光源，环境越亮它的贡献越小，日光下开满也只占屏幕反射光的
百分之一二。原厂曲线却是越亮越亮，4500 lux 以上才关灯（见上面第一张表）。默认换成第二张表，可在
[`device/curve.conf`](device/curve.conf) 里改。

### 安装

在 Kindle 上拿到 root SSH（KOReader 的 SSH 服务，端口 2222），然后在电脑上：

```sh
./deploy.sh <kindle-ip> 2222 apply
```

脚本放到 `/mnt/us/alscurve/`，插件放到 KOReader 的 `plugins/`（装了 KOReader 才放），然后应用曲线并
打开自动亮度。首次应用时原厂表备份到 `/mnt/us/alscurve/backup/stock.bin`。重启 KOReader 后插件生效。

应用曲线会重启 `powerd`：前光闪一下，约 6 秒。

### 使用

平时不用管。觉得某个环境下太亮或太暗，直接调亮度：系统把这个亮度记到当前环境光所在的那一档
（共 10 档），重启后也保留。

KOReader 菜单 → 设置（齿轮）→ 屏幕 → **自动亮度曲线**：

| 菜单项 | 作用 |
| --- | --- |
| 原生自动亮度 | 开关系统自动亮度 |
| 暗处缓慢再降低 | 最暗一档里，约 30 分钟内把亮度再降约四分之一 |
| 查看当前曲线与读数 | 当前环境光、亮度、各档的值，标出手动调过的档 |
| 把手动调整并入曲线 | 把手动调过的档写进 `curve.conf`，相邻档跟着变一部分（隔一档一半，隔两档四分之一） |
| 重新应用 curve.conf | 手动编辑 `/mnt/us/alscurve/curve.conf` 之后用 |
| 重置为默认曲线 | 丢弃学习结果 |
| 恢复原厂曲线 | 换回备份的原厂表 |

命令行等价物：

```sh
sh /mnt/us/alscurve/alscurve.sh status | apply | learn | reset | restore | on | off | nl-on | nl-off | watch
```

插件还负责让 KOReader 和原生自动亮度保持同步（否则 KOReader 用的是过期的缓存亮度，唤醒时还会把它
写回去，被系统当成你的偏好记下来）。插件是可选的，脚本可以单独用。

### 卸载

```sh
sh /mnt/us/alscurve/alscurve.sh restore
rm -r /mnt/us/alscurve /mnt/us/koreader/plugins/alscurve.koplugin
```

### 注意

- 只在上面那台设备上验证过。其他带光感的机型（Oasis、Voyage、Scribe、PW5 签名版）表的位置和格式
  可能不同，先读 [docs/how-it-works.md](docs/how-it-works.md)。设备上没有
  `/var/local/system/cafl_als_conf.bin` 的话不要执行 `apply`。
- 自动亮度开着时，系统把**任何**手动设的亮度都当成「这个环境光下要这个亮度」，包括把灯关掉
  （记成 0）。再手动调回来就会重新记住。
- 不要在自动亮度开着时自己 `restart powerd`：它会在前光初始化之前设亮度，灯会灭。把自动亮度关了
  再开即可恢复，脚本已经按正确顺序处理。
- 系统更新后如果曲线变回原厂，重新 `apply` 一次。

### 原理

表的格式、`powerd` 怎么选档和学习、踩过的坑，见 [docs/how-it-works.md](docs/how-it-works.md)。
