# BallGesture

> 日本語の説明は[こちら](#日本語)にあります。

Hold a key, move your trackball, and BallGesture turns that movement into scrolling, zooming, or gestures. Release the key and your pointer behaves normally again.

It was built for trackballs, where spinning the ball is comfortable but reaching for a scroll ring or a modifier chord is not. It works with any mouse or trackpad as well.

BallGesture lives in the menu bar. Its one window is the settings window.

## Requirements

- macOS 13 or later. Developed and tested on macOS 26; earlier versions should work but have not been verified.
- Apple Silicon or Intel (the released build is universal)
- Accessibility permission (required — see below)

BallGesture watches keyboard and mouse events through a `CGEventTap`, which macOS only allows with Accessibility permission. On first launch, open **Settings… → General** from the menu bar icon and use the **Open Accessibility Settings** button, then allow BallGesture under System Settings → Privacy & Security → Accessibility. Once permission is granted, the event tap starts within a few seconds — no restart needed.

## Installation

### Download the app

1. Download the `.zip` from the [Releases](https://github.com/noki1213/BallGesture/releases) page.
2. Unzip it and move `BallGesture.app` into your Applications folder.
3. Open it. **macOS will refuse the first time** — see below.

BallGesture is not notarized by Apple, because notarization requires a paid Apple Developer Program membership that I do not have. macOS therefore treats it as coming from an unidentified developer and blocks the first launch. This is expected, and you have two ways past it:

- Open System Settings → Privacy & Security, scroll to the bottom, and click **Open Anyway** next to the BallGesture message. Then open the app again.
- Or clear the quarantine flag from the terminal, then open it normally:

  ```sh
  xattr -cr /Applications/BallGesture.app
  ```

Only the first launch is affected. If you would rather not rely on a binary from a stranger, build it yourself instead — that is what the next section is for.

### Build from source

Requires Xcode. No Apple Developer account needed.

```sh
git clone https://github.com/noki1213/BallGesture.git
cd BallGesture
xcodebuild -scheme BallGesture -configuration Release -derivedDataPath build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
rm -rf /Applications/BallGesture.app
cp -R build/Build/Products/Release/BallGesture.app /Applications/
```

This builds a Release build signed for your Mac alone (ad-hoc, no account involved) and copies it to Applications, replacing any older copy — quit the app first if it is running. Because you built it locally, macOS does not quarantine it and there is no first-launch prompt.

To build from the Xcode GUI instead, open `BallGesture.xcodeproj` and build the BallGesture scheme. Signing is left unset in the project, so Xcode will sign it to run locally without asking for an account.

## Usage

Each mode is bound to a trigger key. Hold the key, move the ball, release. All six keys can be reassigned in the settings window. A trackpad works the same way: hold the key and slide one finger.

### Scroll Mode — hold F15

Moving the ball scrolls instead of moving the pointer. The pointer stays where it was.

Flick the ball — move it fast and then let go — and momentum scrolling takes over, the same feel as a trackpad flick. Momentum keeps running after you release F15. Moving the ball again during momentum returns you to normal scrolling; pressing F15 again or clicking stops it.

### Zoom Mode — hold F16

Moving the ball zooms in and out. Three methods are available, because applications differ in what they accept:

| Method | Sends | Works well in |
| --- | --- | --- |
| Pinch Gesture | A synthesized trackpad pinch | Preview, Photos, Maps |
| Ctrl + Scroll | Ctrl held with scroll events | System zoom, many editors |
| Cmd + Scroll | Cmd held with scroll events | Browsers, text editors |

### Gesture Mode — hold F17

Move the ball past a threshold in one direction and release. The distance required is configurable (default 50 px). A swipe has to be clearly horizontal or vertical — one axis must dominate the other by 2× — so diagonal movement does not fire the wrong action.

| Direction | Action | Sends |
| --- | --- | --- |
| Left | Back | `Cmd + [` |
| Right | Forward | `Cmd + ]` |
| Up | Mission Control | Launches Mission Control directly |
| Down | Show Desktop | `Cmd + Option + Ctrl + D` |

Left and right send the standard back/forward shortcut, so what they do depends on the front application — browsers navigate history, Finder goes back a folder.

**The Down gesture needs one-time setup.** It sends `Cmd + Option + Ctrl + D` rather than F11, because F11 is frequently intercepted by macOS or by remapping tools. Assign that combination yourself under System Settings → Keyboard → Keyboard Shortcuts → Mission Control → Show Desktop. Without that assignment, the Down gesture does nothing.

### CAD Mode — hold F18 / F19 / F20

Three keys move the view in 3D apps such as CAD tools, slicers, and WebGL viewers in a browser:

| Key | Action | Default output |
| --- | --- | --- |
| F18 | Pan | Right drag |
| F19 | Zoom | Wheel |
| F20 | Rotate | Left drag |

The defaults follow the common 3D mouse layout used by Bambu Studio, PrusaSlicer, OpenSCAD, and three.js `OrbitControls`. While a key is held, BallGesture presses the chosen button at the pointer and drags it with the ball; on release the button is let go and the pointer returns to where it started. A drag that reaches the edge of the screen is picked up again from the starting point, so the view keeps turning.

Each action can send any of these: Left Drag, Right Drag, Middle Drag, Shift + Middle Drag, Scroll, Shift + Scroll, Pinch, or Wheel. Zoom uses vertical movement only; moving up zooms in. Each action also has its own **Reverse** switch, independent of the scroll direction setting.

Apps that navigate differently get their own settings. The CAD page in the settings window shows every app under **Apps**, each with its own Pan, Zoom and Rotate output, starting with **All Other Apps**. Use **Add App** to add a running app or one from /Applications, and **Remove** on an app to go back to All Other Apps. The app that is frontmost when you press the key decides which settings apply. For example, Autodesk Fusion with its trackpad-style navigation works with:

| Action | Output |
| --- | --- |
| Pan | Scroll |
| Zoom | Pinch |
| Rotate | Shift + Scroll |

With Fusion's mouse navigation instead, use Middle Drag for Pan and Shift + Middle Drag for Rotate.

Some apps pan on Shift + two-finger trackpad scroll with a fixed direction, so the view moves against your fingers whatever the natural scrolling setting says; Bambu Studio is one. Select the app under **Apps** and turn on **Reverse Shift + Trackpad Scroll** to flip that gesture while the app is frontmost. The switch is off by default and exists per app, not for All Other Apps. It only affects a real trackpad's scrolling with Shift held: mouse wheels, pinches, drags, and the scrolls BallGesture itself sends stay as they are.

### Auto Mouse Layer — move the ball, then press J / K / L

For a trackball and a keyboard that are separate devices, the way keyboard firmware such as QMK or ZMK switches to a mouse layer while the ball moves. Turn on **Auto Mouse Layer** on the Mouse Layer page of the settings window. Once the pointer moves, these keys click at the pointer instead of typing:

| Key | Sends |
| --- | --- |
| J | Left click |
| K | Right click |
| L | Middle click |

Holding a key and moving the ball drags; pressing it twice quickly double-clicks, and modifiers held with it apply to the click. The layer turns off once the pointer has rested for the set time (700 ms by default), or at once when any other key is pressed, so typing right after moving the ball is not held up. A slight bump of the ball while typing does not turn it on.

Keyboards with home row mods send a modifier instead of the letter while J, K or L is held, so holding the letter alone cannot drag. Set **Hold Keys** to those modifiers (for example Right Control, Right Command and Right Option): while the layer is on, holding the key presses the button once the keyboard sends its modifier, and the modifier itself is kept off the click.

**Hold Keys** also take ordinary keys. While the layer is on, such a key does not type as it goes down: moving the ball about 10 points while it is down presses the button until the key is released; released without moving the ball, however long it was held, or followed by another key, it types as usual.

**Device** chooses whose movement turns the layer on. **Any Pointer** reacts to every mouse and trackpad. Choosing one device — your trackball, so the trackpad does not turn on the layer — needs Input Monitoring permission as well (System Settings → Privacy & Security → Input Monitoring), because only the HID layer knows which device moved.

## Settings

The menu bar icon opens a small panel with the **Enabled** switch, the Accessibility status, **Settings…** and **Quit**. **Settings…** opens the settings window, which lists its pages on the left — General, Scroll, Zoom, Gesture, CAD and Mouse Layer — and shows the chosen page on the right. Changes apply as soon as they are made.

To assign a key, click the key box and press the key. For a trigger key, hold modifiers while pressing it to assign a combination such as ⌘⇧X. Press Esc or click the box again to cancel. Opening BallGesture again from Finder or Spotlight while it runs also opens the settings window, and so does its URL:

| URL | Opens |
| --- | --- |
| `ballgesture://settings` | The settings window |
| `ballgesture://settings/<page>` | One page: `general`, `scroll`, `zoom`, `gesture`, `cad`, `mouse-layer` |

```sh
open ballgesture://settings/cad
```

| Setting | Default | Range |
| --- | --- | --- |
| Enabled | On | — |
| Trigger keys | F15 / F16 / F17, CAD: F18 / F19 / F20 | Any key, optionally with modifiers; a key already in use cannot be reused |
| Scroll sensitivity | 1.0 | 0.1 – 5.0 |
| Natural scroll direction | On | — |
| Momentum scrolling | On | — |
| Momentum strength | 0.5 | 0.0 – 1.0 |
| Zoom sensitivity | 1.0 | 0.1 – 5.0 |
| Zoom method | Pinch Gesture | Pinch / Ctrl+Scroll / Cmd+Scroll |
| Gesture distance | 50 px | 10 – 200 px |
| CAD output and Reverse | Pan: Right Drag, Zoom: Wheel, Rotate: Left Drag | Per action, for all apps or per app |
| CAD sensitivity | 1.0 | 0.1 – 5.0 |
| Reverse Shift + Trackpad Scroll | Off | Per app |
| Auto Mouse Layer | Off | — |
| Auto Mouse Layer device | Any Pointer | Any Pointer or one connected device |
| Auto Mouse Layer keys | Left: J, Right: K, Middle: L | Any key without modifiers; a key already in use cannot be reused |
| Auto Mouse Layer hold keys | None | Any key without modifiers, including modifier keys such as Right Command |
| Auto Mouse Layer time | 700 ms | 200 – 2000 ms |

The panel and the General page show live Accessibility status: green when the event tap is running, yellow while waiting for permission and retrying, red when permission is denied.

### Settings file

Settings are stored in `~/.config/ballgesture/config.json`, which can be edited by hand; saved edits apply within a second, without restarting. The file may be a symbolic link (for example into a dotfiles repository): BallGesture follows the link, writes to its target and leaves the link in place. Keys BallGesture does not know are kept when it writes. A value it cannot read falls back to its default, and the General page says which one; a file that is not valid JSON is never overwritten.

Keys are written by name: `f15`, `j`, `space`, `right_cmd`, `left_option`, and so on. A trigger key can carry modifiers joined with `+`: `cmd+shift+x`, `ctrl+f13`. The modifiers are `ctrl`, `option`, `shift` and `cmd` (`control`, `opt`, `alt` and `command` also work), either side, in any order and any case. A bare trigger key such as `f15` works with any modifiers held, and when a combination and a bare key both match, the combination wins. A setting takes one key (`"f15"`), a list for several keys (`["f15", "cmd+f16"]`), or `""` for none. The Auto Mouse Layer keys and hold keys take bare keys only, without modifiers.

```json
{
  "enabled": true,
  "scroll": { "trigger": "f15", "naturalDirection": true, "sensitivity": 1, "momentum": true, "momentumStrength": 0.5 },
  "zoom": { "trigger": "f16", "method": "pinch", "sensitivity": 1 },
  "gesture": { "trigger": "f17", "distance": 50 },
  "cad": {
    "keys": { "pan": "f18", "zoom": "f19", "rotate": "f20" },
    "sensitivity": 1,
    "default": {
      "pan": { "output": "rightDrag", "reversed": false },
      "zoom": { "output": "wheel", "reversed": false },
      "rotate": { "output": "leftDrag", "reversed": false }
    },
    "apps": [
      {
        "bundleID": "com.example.app",
        "pan": { "output": "middleDrag", "reversed": false },
        "zoom": { "output": "scroll", "reversed": false },
        "rotate": { "output": "rightDrag", "reversed": false },
        "reverseShiftTrackpadScroll": false
      }
    ]
  },
  "mouseLayer": {
    "enabled": false,
    "stayOnSeconds": 0.7,
    "keys": { "left": "j", "right": "k", "middle": "l" },
    "holdKeys": { "left": "", "right": "", "middle": "" }
  }
}
```

`method` is `pinch`, `ctrlScroll` or `cmdScroll`. `output` is `leftDrag`, `rightDrag`, `middleDrag`, `shiftMiddleDrag`, `scroll`, `shiftScroll`, `pinch` or `wheel`. `mouseLayer.device` is written when one device is chosen and left out for any pointer.

## Security and Privacy

BallGesture reads keyboard and mouse events, so it is worth being explicit about what it does with them.

- **No network access.** The app contains no networking code at all. Nothing is uploaded, and there is no telemetry, analytics, or crash reporting.
- **Nothing is recorded.** Events are inspected in memory to decide whether a trigger key is held, then discarded. No keystroke or pointer data is written to disk.
- **The only thing stored** is your settings, in the plist file listed above.
- **Accessibility permission** is required because macOS gates event taps behind it. This is the same permission used by tools like Karabiner-Elements and Mac Mouse Fix.
- **Input Monitoring permission** is requested only when the Auto Mouse Layer watches one chosen device. BallGesture then reads that device's movement reports, and nothing else.

The source is here in full, so you can verify all of this rather than take my word for it.

## Known Limitations

- **Only tested on macOS 26.** The app is built for macOS 13 and later and uses nothing newer, but I have no older machines to test on, so behaviour there is unverified.
- **Not notarized.** See the installation section. Without a paid Apple Developer account the first launch has to be approved manually.
- **Mac Mouse Fix.** I use BallGesture alongside Mac Mouse Fix and have not run into problems, but the two have not been tested together exhaustively. Both apps intercept and re-emit mouse events, so conflicts are possible in configurations I have not tried. If the pointer behaves oddly during a mode, quit Mac Mouse Fix to check whether it is involved.
- **Zoom depends on the application.** No zoom method works everywhere. If one does nothing in a given app, try another.
- **Secure input fields.** While macOS secure input is active — a password field, for example — event taps are suppressed system-wide and the trigger keys will not respond. This affects all event-tap-based tools, not just this one.

## Troubleshooting

**The menu bar icon does not appear.** If you use a menu bar manager such as Ice or Bartender, a newly added icon is often placed in the hidden section, which looks identical to the app failing to launch. Open the manager's layout settings and move BallGesture to the visible section. Dragging the icon directly on the menu bar can fail with these tools, so use their own settings screen.

**The trigger keys do nothing even though Accessibility is switched on.** Rebuilding an unsigned app changes its signature, and macOS may keep the old, now-mismatched permission entry. Reset it and grant it again:

```sh
tccutil reset Accessibility com.noki.BallGesture
```

Then re-enable BallGesture in System Settings and restart it. The General page in the settings window has a **Copy Command** button that copies this line for you.

**Working out what is happening.** BallGesture logs trigger key presses, mode transitions, and event tap creation:

```sh
log show --predicate 'process == "BallGesture"' --last 5m
```

## License

MIT License. See [LICENSE](LICENSE).

---

<a id="日本語"></a>

# BallGesture（日本語）

キーを押している間だけ、トラックボールの動きをスクロール・ズーム・ジェスチャーに変換する macOS アプリです。キーを離せばポインタは元の動作に戻ります。

トラックボールのために作りました。ボールを回すのは快適なのに、スクロールリングに指を伸ばしたり修飾キーを押さえたりするのは快適ではない、という不満が出発点です。普通のマウスやトラックパッドでも動きます。

メニューバーに常駐します。ウィンドウは設定画面だけです。

## 動作環境

- macOS 13 以降。開発と動作確認は macOS 26 で行っています。それより古いバージョンでも動作するはずですが、検証はしていません。
- Apple Silicon / Intel（配布しているアプリは両対応）
- アクセシビリティ権限（必須）

BallGesture は `CGEventTap` でキーボードとマウスのイベントを監視しますが、macOS はこれをアクセシビリティ権限がある場合にしか許可しません。初回はメニューバーアイコンの **Settings… → General** を開き **Open Accessibility Settings** ボタンから、システム設定 → プライバシーとセキュリティ → アクセシビリティ で BallGesture を許可してください。許可すれば数秒以内に自動でイベントタップが起動するので、アプリの再起動は不要です。

## インストール

### アプリをダウンロードする

1. [Releases](https://github.com/noki1213/BallGesture/releases) から `.zip` をダウンロードします。
2. 展開して、`BallGesture.app` をアプリケーションフォルダに入れます。
3. 開きます。**初回は macOS に拒否されます**（下記参照）。

BallGesture は Apple の公証（notarization）を受けていません。公証には有料の Apple Developer Program のメンバーシップが必要で、私が持っていないためです。そのため macOS は「開発元が未確認のアプリ」として初回起動をブロックします。これは想定どおりの動作で、通す方法が2つあります。

- システム設定 → プライバシーとセキュリティ を開き、一番下までスクロールして、BallGesture についてのメッセージの横にある **このまま開く** をクリックします。そのあともう一度アプリを開いてください。
- またはターミナルで隔離属性を外してから、普通に開きます。

  ```sh
  xattr -cr /Applications/BallGesture.app
  ```

影響があるのは初回だけです。知らない人が作ったバイナリを実行したくない場合は、次のセクションの方法で自分でビルドしてください。

### ソースからビルドする

Xcode が必要です。Apple Developer アカウントは不要です。

```sh
git clone https://github.com/noki1213/BallGesture.git
cd BallGesture
xcodebuild -scheme BallGesture -configuration Release -derivedDataPath build \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
rm -rf /Applications/BallGesture.app
cp -R build/Build/Products/Release/BallGesture.app /Applications/
```

この Mac 専用の署名（アカウント不要のアドホック署名）を付けた Release ビルドを作り、アプリケーションフォルダにコピーします。古いものがあれば置き換えるので、起動中なら先に終了してください。自分でビルドしたアプリは macOS に隔離されないため、初回起動の確認は出ません。

Xcode の画面からビルドする場合は、`BallGesture.xcodeproj` を開いて BallGesture スキームをビルドしてください。プロジェクト側で署名の設定を空にしてあるので、アカウントを求められることなくローカル実行用の署名が付きます。

## 使い方

各モードにトリガーキーが割り当てられています。キーを押しながらボールを動かし、離す、という操作です。6つのキーはすべて設定画面で変更できます。トラックパッドでも、キーを押しながら1本指でなぞれば同じように動きます。

### Scroll Mode — F15 を押しながら

ボールを動かすとポインタではなく画面がスクロールします。ポインタはその場に固定されます。

ボールを弾く（勢いよく動かしてすぐ放す）と慣性スクロールに移行します。トラックパッドでフリックしたときと同じ感触です。慣性は F15 を離した後も続きます。慣性中にボールを動かせば通常のスクロールに戻り、F15 をもう一度押すかクリックすれば止まります。

### Zoom Mode — F16 を押しながら

ボールを動かすと拡大・縮小します。アプリによって受け付ける方式が違うため、3種類から選べます。

| 方式 | 送るもの | 相性の良いアプリ |
| --- | --- | --- |
| Pinch Gesture | トラックパッドのピンチを合成 | プレビュー、写真、マップ |
| Ctrl + Scroll | Ctrl を押しながらのスクロール | システムズーム、多くのエディタ |
| Cmd + Scroll | Cmd を押しながらのスクロール | ブラウザ、テキストエディタ |

### Gesture Mode — F17 を押しながら

一定距離以上ボールを動かして離すと、その方向に応じた操作が実行されます。距離は変更できます（初期値 50 px）。斜めの動きで誤爆しないよう、片方の軸がもう片方の 2 倍以上動いていないと発動しません。

| 方向 | 動作 | 送るもの |
| --- | --- | --- |
| 左 | 戻る | `Cmd + [` |
| 右 | 進む | `Cmd + ]` |
| 上 | Mission Control | Mission Control を直接起動 |
| 下 | デスクトップを表示 | `Cmd + Option + Ctrl + D` |

左右は標準の「戻る／進む」ショートカットを送るので、実際の動作は最前面のアプリ次第です。ブラウザなら履歴を移動し、Finder なら1つ前のフォルダに戻ります。

**下方向だけは最初に設定が必要です。** F11 ではなく `Cmd + Option + Ctrl + D` を送っています。F11 は macOS 自体やキー変更ツールに横取りされることが多いためです。システム設定 → キーボード → キーボードショートカット → Mission Control → デスクトップを表示 に、この組み合わせを自分で割り当ててください。割り当てていない場合、下方向のジェスチャーは何も起こりません。

### CAD Mode — F18 / F19 / F20 を押しながら

CAD、スライサー、ブラウザ内の WebGL ビューアなど、3D 画面の視点を3つのキーで動かします。

| キー | 操作 | 初期値 |
| --- | --- | --- |
| F18 | 平行移動（Pan） | 右ドラッグ |
| F19 | ズーム（Zoom） | ホイール |
| F20 | 回転（Rotate） | 左ドラッグ |

初期値は Bambu Studio・PrusaSlicer・OpenSCAD・three.js の `OrbitControls` に共通するマウス操作に合わせています。キーを押している間、ポインタの位置でボタンを押し、ボールの動きに合わせてドラッグします。キーを離すとボタンを放し、ポインタは押し始めた位置に戻ります。ドラッグが画面の端に届いたときは押し始めた位置からつかみ直すので、同じ向きに回し続けられます。

各操作で送るものは Left Drag・Right Drag・Middle Drag・Shift + Middle Drag・Scroll・Shift + Scroll・Pinch・Wheel から選べます。ズームは上下の動きだけを使い、上に動かすと拡大します。操作ごとに **Reverse**（向きを逆にする）があり、スクロールの向きの設定とは別に効きます。

操作が違うアプリには専用の設定を作れます。設定画面の CAD ページの **Apps** に、先頭の **All Other Apps**（ほかのすべてのアプリ）と、専用の設定があるアプリが、それぞれの Pan・Zoom・Rotate の送るものと一緒に並びます。アプリを足すときは **Add App** から、起動中のアプリか /Applications のアプリを選びます。**Remove** で外すと All Other Apps の設定に戻ります。キーを押した瞬間に最前面にあるアプリの設定が使われます。たとえば Autodesk Fusion のトラックパッド向けの操作なら次の設定で動きます。

| 操作 | 送るもの |
| --- | --- |
| Pan | Scroll |
| Zoom | Pinch |
| Rotate | Shift + Scroll |

Fusion をマウス向けの操作で使うなら、Pan を Middle Drag、Rotate を Shift + Middle Drag にします。

Shift を押しながらのトラックパッドの2本指スクロールで、向きを固定してパンするアプリがあります（Bambu Studio など）。ナチュラルスクロールの設定にかかわらず、視点が指と逆に動きます。**Apps** でそのアプリを選んで **Reverse Shift + Trackpad Scroll** をオンにすると、そのアプリが最前面の間だけこの操作の向きが逆になります。初期値はオフで、アプリごとの設定です（All Other Apps にはありません）。変わるのは Shift を押しながらの実際のトラックパッドのスクロールだけで、マウスホイール・ピンチ・ドラッグ・BallGesture 自身が送るスクロールはそのままです。

### Auto Mouse Layer — ボールを動かしてから J / K / L

トラックボールとキーボードが別々の機器でも、QMK や ZMK などのキーボードのファームウェアが持つ「ボールを動かしている間だけマウスレイヤーに切り替わる」動きを使えます。設定画面の Mouse Layer ページで **Auto Mouse Layer** をオンにします。ポインタが動くと、次のキーが文字の代わりにポインタの位置でクリックします。

| キー | 送るもの |
| --- | --- |
| J | 左クリック |
| K | 右クリック |
| L | 中クリック |

キーを押したままボールを動かすとドラッグ、すばやく2回押すとダブルクリックになり、一緒に押した修飾キーはクリックに付きます。ポインタが設定した時間（初期値 700 ms）止まっているか、ほかのキーを押すとすぐに切れるので、ボールを動かした直後に文字を打っても待たされません。打っている途中にボールに少し触れたくらいでは入りません。

ホームロウモッドを使うキーボードは、J・K・L を長押しすると文字ではなく修飾キーを送るので、文字だけではドラッグできません。**Hold Keys** にその修飾キー（たとえば右 Control・右 Command・右 Option）を設定すると、レイヤー中に長押ししてキーボードが修飾キーを送ったところでボタンが押されます。修飾キーそのものはクリックに付きません。

**Hold Keys** には普通のキーも設定できます。レイヤー中は、そのキーは押した時点では文字を打ちません。押している間にボールを 10 ポイントほど動かすと、離すまでボタンを押します。ボールを動かさずに離したとき（長く押していても）や、続けてほかのキーを押したときは、いつもどおり文字を打ちます。

**Device** で、どの機器の動きでレイヤーに入るかを選びます。**Any Pointer** はすべてのマウスとトラックパッドに反応します。1台だけ（トラックパッドで入らないようにトラックボールだけ、など）を選ぶときは、どの機器が動いたかを HID から読むため、入力監視の権限も要ります（システム設定 → プライバシーとセキュリティ → 入力監視）。

## 設定項目

メニューバーのアイコンをクリックすると、**Enabled** のスイッチ・アクセシビリティの状態・**Settings…**・**Quit** だけの小さなパネルが開きます。**Settings…** で設定画面のウィンドウが開きます。左にページ（General・Scroll・Zoom・Gesture・CAD・Mouse Layer）が並び、選んだページの中身が右に出ます。変更はその場で効きます。

キーを割り当てるときは、キーの枠をクリックしてから割り当てたいキーを押します。トリガーキーは、修飾キーを押しながら押すと ⌘⇧X のような組み合わせを割り当てられます。Esc か、枠をもう一度クリックすると取り消せます。起動中の BallGesture を Finder や Spotlight からもう一度開いたときと、次の URL でも設定画面が開きます。

| URL | 開くもの |
| --- | --- |
| `ballgesture://settings` | 設定画面 |
| `ballgesture://settings/<ページ>` | そのページ：`general`・`scroll`・`zoom`・`gesture`・`cad`・`mouse-layer` |

```sh
open ballgesture://settings/cad
```

| 設定 | 初期値 | 範囲 |
| --- | --- | --- |
| Enabled | オン | — |
| トリガーキー | F15 / F16 / F17、CAD は F18 / F19 / F20 | 任意のキー（修飾キーとの組み合わせも可）。他のモードで使用中のキーは選択不可 |
| スクロール感度 | 1.0 | 0.1 – 5.0 |
| ナチュラルスクロール方向 | オン | — |
| 慣性スクロール | オン | — |
| 慣性の強さ | 0.5 | 0.0 – 1.0 |
| ズーム感度 | 1.0 | 0.1 – 5.0 |
| ズーム方式 | Pinch Gesture | Pinch / Ctrl+Scroll / Cmd+Scroll |
| ジェスチャー距離 | 50 px | 10 – 200 px |
| CAD の送るもの・Reverse | Pan: Right Drag、Zoom: Wheel、Rotate: Left Drag | 操作ごと。全アプリ共通かアプリごと |
| CAD の感度 | 1.0 | 0.1 – 5.0 |
| Reverse Shift + Trackpad Scroll | オフ | アプリごと |
| Auto Mouse Layer | オフ | — |
| Auto Mouse Layer の機器 | Any Pointer | Any Pointer か、つながっている1台 |
| Auto Mouse Layer のキー | 左: J、右: K、中: L | 修飾キーなしの任意のキー。他で使用中のキーは選択不可 |
| Auto Mouse Layer の長押しキー | なし | 修飾キーなしの任意のキー（右 Command などの修飾キー自体は可） |
| Auto Mouse Layer の時間 | 700 ms | 200 – 2000 ms |

パネルと General ページにはアクセシビリティの状態が出ます。緑はイベントタップ稼働中、黄は権限待ちで自動リトライ中、赤は未許可です。

### 設定ファイル

設定は `~/.config/ballgesture/config.json` に保存されます。手で書き換えてもよく、保存すれば1秒以内に再起動なしで効きます。このファイルはシンボリックリンク（dotfiles のリポジトリへのリンクなど）でもかまいません。BallGesture はリンクをたどってリンク先に書き込み、リンクはそのまま残します。BallGesture が知らない項目は、書き込むときも残します。読めない値はその項目だけ初期値に戻し、どの項目かを General ページに出します。JSON として読めないファイルには書き込みません。

キーは名前で書きます：`f15`・`j`・`space`・`right_cmd`・`left_option` など。トリガーキーは `+` でつないで修飾キーを付けられます：`cmd+shift+x`・`ctrl+f13`。修飾キーは `ctrl`・`option`・`shift`・`cmd`（`control`・`opt`・`alt`・`command` も可）で、左右どちらでも、順序・大文字小文字は問いません。`f15` のように修飾キーなしで書いたトリガーキーは、どんな修飾キーを押していても効き、組み合わせと修飾キーなしの両方が当てはまるときは組み合わせが優先されます。1つの項目には、キー1つ（`"f15"`）、複数なら配列（`["f15", "cmd+f16"]`）、なしなら `""` を書きます。Auto Mouse Layer のキーと長押しキーは、修飾キーなしのキーだけ書けます。項目の形は英語版の例を見てください。

## セキュリティとプライバシー

キーボードとマウスの入力を読むアプリなので、それをどう扱っているかを明示しておきます。

- **ネットワーク通信は一切しません。** ネットワーク関連のコードがそもそも含まれていません。送信されるものはなく、テレメトリも解析も、クラッシュレポートの送信もありません。
- **入力は記録しません。** イベントはトリガーキーが押されているかを判定するためだけにメモリ上で参照し、そのまま破棄します。キー入力やポインタの情報をディスクに書き出すことはありません。
- **保存しているのは設定だけ**で、上に書いた plist ファイルに入っています。
- **アクセシビリティ権限が必要な理由**は、macOS がイベントタップをこの権限の下に置いているためです。Karabiner-Elements や Mac Mouse Fix が要求するものと同じ権限です。
- **入力監視の権限**は、Auto Mouse Layer で機器を1台選んだときだけ求めます。そのとき読むのは、選んだ機器の動きの報告だけです。

ソースコードは全て公開されているので、以上は実際に確認できます。

## 既知の制限

- **動作確認は macOS 26 でのみ行っています。** macOS 13 以降向けにビルドしており、それより新しい機能は使っていませんが、古い環境が手元にないため実際の挙動は未検証です。
- **公証を受けていません。** インストールの項を参照してください。有料の Apple Developer アカウントが無いため、初回起動を手動で許可する必要があります。
- **Mac Mouse Fix との併用。** 私自身が併用していて問題が出たことはありませんが、網羅的に検証はしていません。どちらもマウスイベントを横取りして再送出するアプリなので、試していない設定では衝突が起きる可能性があります。モード中にポインタの挙動がおかしいときは、Mac Mouse Fix を終了させて切り分けてみてください。
- **ズームはアプリに依存します。** どの方式でも全アプリで動くわけではありません。効かない場合は別の方式を試してください。
- **セキュア入力中は反応しません。** パスワード欄などで macOS のセキュア入力が有効になっている間は、イベントタップがシステム全体で抑制されるためトリガーキーが効きません。これはイベントタップを使うツール全般に共通の挙動です。

## うまくいかないとき

**メニューバーにアイコンが出ない。** Ice や Bartender などのメニューバー管理アプリを使っている場合、新しく増えたアイコンは隠し領域に入れられることが多く、起動に失敗したように見えます。管理アプリ側のレイアウト設定を開いて、BallGesture を表示領域に移動してください。メニューバー上でアイコンを直接ドラッグする操作はこれらのツールと相性が悪いため、設定画面から行うのが確実です。

**アクセシビリティがオンなのにトリガーキーが効かない。** 未署名アプリはビルドし直すたびに署名が変わるため、macOS が古い権限エントリを保持したままになることがあります。次のコマンドでリセットしてから許可し直してください。

```sh
tccutil reset Accessibility com.noki.BallGesture
```

その後システム設定で BallGesture を許可し直し、アプリを再起動します。設定画面の General ページの **Copy Command** ボタンでこの行をコピーできます。

**何が起きているか調べる。** トリガーキーの押下、モードの開始と終了、イベントタップの生成可否がログに出ます。

```sh
log show --predicate 'process == "BallGesture"' --last 5m
```

## ライセンス

MIT License です。[LICENSE](LICENSE) を参照してください。
