# 网页皮肤数据接口 v1

皮肤在页面里通过 `vibeUsage` 对象拿数据：

| 键 | 内容 |
|---|---|
| `vibeUsage.interfaceVersion` | 接口版本，现在是 `1` |
| `vibeUsage.capabilities` | 本 App 支持的字段组名和动作名。v1 的字段组是 `meta`、`app`、`account`、`sync`、`usage`、`activity`、`quota`；动作是 `checkForUpdates`、`openSettings`、`openWeb`、`quit`、`refreshQuotas`、`resizeHeight`、`setFilters`、`setPeriod`、`syncUsage`、`useDefaultPanel`，小存储是 `storage`，后续能力随功能上线追加。列表按名字排序。用 `capabilities.includes(名字)` 判断；皮肤清单的 `requires` 也按这个列表核对 |
| `vibeUsage.data` | 只读快照，结构见下文；收到第一份推送之前是 `null` |
| `vibeUsage.onUpdate(callback)` | 每收到一份新快照就调用一次 `callback(data)`，见「推送」 |
| `vibeUsage.action(name, args)` | 请 App 做一件事，返回带回执的 Promise，见「动作」 |
| `vibeUsage.storage.get(key)` / `set(key, value)` | 这个皮肤自己的小存储，返回带回执的 Promise，见「小存储」 |

快照只包含面板上本来就有的数字，统一按新版面板的统计口径生成，和用户选的「新版 / 经典」无关。生成快照不会触发任何读取。代码在 `VibeUsage/Models/SkinData.swift`，测试在 `Tests/VibeUsageTests/SkinDataTests.swift`。

## 推送

- 页面常在面板关着时就加载好；面板开着时加载完成就推第一份快照，关着时加载完的，打开面板时推。之后每次打开面板，都会再推一份当时的快照。所以皮肤脚本开始运行时 `vibeUsage.data` 还是 `null`，请用 `onUpdate` 接收数据（已经有数据时也可以先画一次）。
- 面板开着时，数据一变就推，最快每 250 毫秒一次，期间的多次变化只推最后那份。面板关着时不推，重新打开时推最新的。
- 「变」按块算：用量或活跃时长读完（读成功、读失败都算）、额度读取状态、已用 / 剩余偏好、深浅色、同步状态、发现或撤回新版本、跨过午夜、换账号或服务器。额度的时间进度（`expectedUtilization`、`alert`）另外每 30 秒更新一次。用量和活跃时长不会只因为时间往前走而重算，所以它们的时段终点可能早于 `meta.generatedAt`。
- 每次都是完整快照，不是增量：`callback` 收到的就是新的 `vibeUsage.data`，和上一份是不同的对象。快照整体冻结，不能修改。
- 推送只是把 App 手上已有的数字交给页面，不会触发任何读取。
- 一个 `callback` 抛错，不影响其他 `callback` 和后续推送。

```js
vibeUsage.onUpdate(render);
if (vibeUsage.data) render(vibeUsage.data);
```

## 动作

`vibeUsage.action(name, args)` 返回 Promise，结果是 App 的回执（冻结对象）。被拒也是正常返回，Promise 不会 reject。代码在 `VibeUsage/Services/Skins/SkinActions.swift`，测试在 `Tests/VibeUsageTests/SkinActionTests.swift`、`SkinWebKitTests.swift` 和 `SkinInputMonitorTests.swift`。

- `{ ok: true }`：App 已受理。
- `{ ok: false, reason }`：被拒，`reason` 见下表。

| `reason` | 含义 |
|---|---|
| `needsUserActivation` | 要在用户刚操作过皮肤之后调用，这次不算 |
| `cooldown` | 冷却中或正在进行，稍后再试（只有 `syncUsage`、`refreshQuotas` 会返回，见「冷却」） |
| `invalidArgs` | 参数不对 |
| `unknownAction` | 本 App 没有这个动作，先用 `capabilities.includes(名字)` 判断 |
| `unavailable` | 当前不可用，例如面板已关闭，或这个页面已被替换 |
| `storageFull` | 小存储写不下，原来的值保留，见「小存储」 |

### 两类动作

- **不碰外界的**：`resizeHeight`、`useDefaultPanel`，以及读写小存储。随时可调，包括页面刚加载时和 `onUpdate` 回调里。
- **会碰外界的**：其余全部动作，`setPeriod`、`setFilters`、`syncUsage`、`refreshQuotas`、`openSettings`、`openWeb`、`checkForUpdates`、`quit`。只有 App 自己看到用户刚操作过皮肤，才会执行：
  - 1 秒内在皮肤里按下鼠标或按键（Esc 和 ⌘ 组合键不算），或者在皮肤弹出的原生菜单里做出选择（下拉框、日期选择）。菜单开着多久都行，以选中的那一刻为准；取消菜单不算。
  - 一次操作里，每种动作最多执行一次：一个按钮可以先后调两个不同的动作，同一个动作第二次会被拒。被拒的调用不占用这次操作。
  - 页面加载中、面板关着、`onUpdate` 回调执行中调用，一律拒绝。脚本模拟的点击（`click()`、`dispatchEvent`）App 看不到，不算。
  - 所以请在 `click`、`change` 这类事件的处理函数里直接调用。

App 只认面板里当前这个页面的主框架发来的调用，参数在 App 这边再校验一遍。页面重新加载、面板关闭、切换皮肤或退回原生面板之后，之前的操作和还没生效的调高一律作废。

不要用 `history.pushState` / `replaceState` 改路径或查询参数，改了以后动作一律返回 `unavailable`。只改 `#` 后面的部分不受影响，请用 `history.replaceState(null, '', '#…')`；直接给 `location.hash` 赋值会被拦下，地址不变。

| 动作 | `args` | 效果 |
|---|---|---|
| `resizeHeight` | `{ height: 数字 }`，单位 pt | 调整面板高度：不低于 200，不超过屏幕可用高度。连着调用只按最后一次；面板关着时调用，下次打开时生效。调过的高度保留到这个页面被替换 |
| `useDefaultPanel` | 不传，或 `{}` | 这次打开改用原生面板，下次打开仍是这个皮肤（不取消皮肤选择）。面板关着时返回 `unavailable` |
| `openWeb` | `{ id: "dashboard" }` 或 `{ id: "leaderboard" }` | 在浏览器打开网页版或排行榜，地址由 App 按当前服务器决定 |
| `setPeriod` | `{ id: "today" }`，`id` 也可以是 `"24h"`、`"7d"`、`"30d"`、`"90d"`；或 `{ id: "custom", from: "2026-11-03", to: "2026-11-18" }` | 切换周期，和原生面板选周期一样，菜单栏数字跟着变。自定义日期只接受 ASCII 数字的公历 `YYYY-MM-DD`，按本地日界，起止两天都算在内，`from` 不晚于 `to`，都不晚于今天；早于 2023-01-01 的日期按 2023-01-01 算。和当前周期相同（自定义时起止两天都相同）就什么都不做，也不推送 |
| `setFilters` | `{ tools, models, terminals }`，每项是字符串数组，可以只给其中几项 | 设置筛选，值取 `usage.options` 里的 `id`（或当前已生效的值）：工具是来源 id，模型是显示名，终端是电脑名；被打码的 `id` 选中打码后相同的全部模型。没给的项保持不变，空数组表示不筛。有一个值不认识，整次返回 `invalidArgs`，什么都不改。和当前相同就什么都不做。菜单栏不跟筛选变 |
| `syncUsage` | 不传，或 `{}` | 同步用量，和面板底栏的「同步用量」一样。没链接账号时返回 `unavailable` |
| `refreshQuotas` | 不传或 `{}`：全部已开启的订阅；`{ provider: "codex" }`：一个订阅，值见 `quota[].provider` | 刷新额度，和面板上的「刷新额度」一样。涉及的订阅有一个正在读，整次返回 `cooldown`；没开启任何订阅、或这个订阅没开启时返回 `unavailable` |
| `openSettings` | 不传或传 `{ page: "general" }`，`page` 也可以是 `"appearance"`、`"skins"`、`"quotas"`、`"sources"`、`"sync"`、`"directories"`、`"about"` | 打开设置窗口的这一页。`"appearance"` 打开外观页，`"skins"` 打开外观页并选中「自定义皮肤」，`"sources"` 打开「用量来源」。不传时和面板的「设置」一样，窗口已开着就停在当前页。没链接账号时，`{ page: "sync" }` 就是去链接 |
| `checkForUpdates` | 不传，或 `{}` | App 已发现新版本（`app.updateAvailable`）时，打开 Sparkle 自己的更新窗口；没有时返回 `unavailable` |
| `quit` | 不传，或 `{}` | 退出 App |

### 冷却

- `syncUsage`：受理后 15 秒内、或正在同步时，返回 `cooldown`。
- `refreshQuotas`：按订阅算，每个订阅受理后 15 秒内不再受理；「全部」和「单个」互相算，涉及的订阅有一个在冷却中，整次返回 `cooldown`。
- 重新加载页面、换皮肤都不清空冷却。冷却只管皮肤发来的调用，面板上的原生按钮不受影响。

内置的「全部数据（开发参考）」皮肤每个动作有一个按钮，参数可以改，按下后显示回执。

```js
button.addEventListener('click', async () => {
  const receipt = await vibeUsage.action('openWeb', { id: 'dashboard' });
  if (!receipt.ok) console.warn(receipt.reason);
});
```

### 预览窗口

在「预览」窗口中，`resizeHeight` 调整当前预览的高度，小存储与同一皮肤的面板共享。其余已知动作返回 `unavailable`，动作名显示在窗口下方。预览按手动筛选显示已有用量和活跃时长。内存中没有对应周期和筛选条件的活跃时长时，`activity.available` 为 `false`。

## 小存储

每个皮肤有一份自己的小存储，用来记用户的选择，比如显示美元还是人民币。页面自己的 `localStorage` 在切换皮肤、退回原生面板、换账号或重启 App 之后就没了，要长期保存请用小存储。代码在 `VibeUsage/Services/Skins/SkinStorage.swift`，测试在 `Tests/VibeUsageTests/SkinStorageTests.swift`。

| 调用 | 回执 |
|---|---|
| `vibeUsage.storage.get(key)` | `{ ok: true, value }`；没有这个键时 `value` 是 `null` |
| `vibeUsage.storage.set(key, value)` | `{ ok: true }`，或 `{ ok: false, reason }` |

- `key` 是字符串。`value` 要能用 `JSON.stringify` 写成 JSON：对象、数组、字符串、数字、布尔、`null`。读回来的是 `JSON.parse` 的结果，所以日期会变成字符串。`undefined`、函数、循环引用、`BigInt` 返回 `invalidArgs`，什么也不写。
- 存 `null` 等于删除这个键。
- 每个皮肤的全部键值按一个紧凑 JSON 对象编码，最多 65,536 个 UTF-8 字节（64 KB），包括括号、引号、转义符和分隔符。写入超限时返回 `storageFull`，保留原值。
- 随时可调，不需要用户刚操作过：页面刚加载时、`onUpdate` 回调里、面板关着时都可以。
- 页面加载时绑定皮肤、账号和服务器。切换账号或服务器后，旧页面的存储调用返回 `unavailable`，新页面首次读写时清空旧存储。「重置配置」立即清空所有皮肤的存储，即使皮肤功能已关闭。同账号、同服务器重启 App 或升级皮肤都会保留存储。
- 重新链接时若读不回配置，存储调用暂时返回 `unavailable`，已有数据保留到账号和服务器确认后再按上述规则处理。
- 「复制为新皮肤」「另存为新皮肤」得到的新皮肤是空存储；删除皮肤时，它的存储一起删除。

```js
const { value } = await vibeUsage.storage.get('currency');
const receipt = await vibeUsage.storage.set('currency', 'cny');
if (!receipt.ok) console.warn(receipt.reason);
```

## 通用约定

- **时间**：ISO 8601 的 UTC 字符串，例如 `"2026-12-02T07:42:00Z"`。按 `meta.timezone` 换成本地时间显示。
- **时段**：`start` 包含在内，`end` 不包含。
- **费用**：用量费用一律是美元原值，字段名带 `Usd`。想显示人民币，就乘 `meta.cnyPerUsd`。
- **Token、秒**：整数。
- **额度百分比**：0–100 的**已用**百分比，不随「已用 / 剩余」偏好变化；按 `meta.quotaDisplayMode` 自己换算显示（剩余 = 100 − 已用）。
- **占比**：0–1 的小数。
- **空与零**：`null` 表示不知道，`0` 表示读到了零。文档里列出的键总会出现，不知道时值写 `null`，不会省略。
- **枚举**：以后可能新增取值。遇到不认识的值，一律按「不可用 / 中性」处理：不报错，不画成告急。
- **兼容**：v1 之后只新增字段、枚举值和能力，不改含义，不删字段。要做不兼容的改动，会开新的接口版本号。

## `meta`

| 字段 | 类型 | 含义 |
|---|---|---|
| `generatedAt` | 时间 | 这份快照对应的时刻 |
| `timezone` | 字符串 | 用户的时区，IANA 名称，例如 `"Asia/Shanghai"` |
| `appearance` | `"dark"` / `"light"` | 皮肤与经典、新版面板都跟随「设置 → 外观」的选择。选择「跟随系统」时，此字段给出系统当前生效的深浅色 |
| `quotaDisplayMode` | `"used"` / `"remaining"` | 用户在设置里选的额度显示方式 |
| `cnyPerUsd` | 数字 | App 显示人民币时用的固定换算，现在是 `7` |
| `appVersion` | 字符串 | App 版本号 |

## `app`、`account`、`sync`

| 字段 | 类型 | 含义 |
|---|---|---|
| `app.updateAvailable` | 布尔 | 有新版本可装 |
| `app.updateVersion` | 字符串或 `null` | 新版本号；没有新版本时为 `null` |
| `account.linked` | 布尔 | 已链接 Vibe Usage 账号。未链接时用量为空，额度照常（额度在本机读取） |
| `sync.state` | `"idle"` / `"syncing"` / `"failed"` | 同步状态。`idle` 也包括刚同步成功；`failed` 表示最近一次同步失败或因系统代理没响应而暂停，不给原因 |
| `sync.lastSuccessAt` | 时间或 `null` | 上次同步成功的时间；从没成功过为 `null` |

## `usage`：费用与 Token

### 口径

- `input` 含缓存写入，`output` 含推理，`cached` 是缓存读取，`tokens` 是三者之和。
- 服务器没算出价格的用量计 0 美元。
- 只按工具、模型、终端筛选。项目只出现在排行里，不能筛选；用户在经典面板里选的项目筛选，在这里不生效。

### 字段

| 字段 | 类型 | 含义 |
|---|---|---|
| `period` | 周期 | 当前选中的周期，见下表 |
| `filters.tools` | 字符串数组 | 生效的工具筛选，元素是来源 id；空数组表示不筛 |
| `filters.models` | 字符串数组 | 生效的模型筛选，元素是模型显示名 |
| `filters.terminals` | 字符串数组 | 生效的终端筛选，元素是电脑名 |
| `options.tools` / `models` / `terminals` | `{ id, name }` 数组 | 可选的筛选值：App 手上那份用量里出现过的全部值，不受已选筛选影响，按 `name` 排序。`figures` 为 `"stale"` 或 `"none"` 时，这份用量可能还是上一个周期的。`id` 是筛选时要传的值，名字为空时 `id` 是空字符串、`name` 是「未知」 |
| `loading` | 布尔 | 当前周期的数字还没到：正在读一个还没有数字的周期（刚切周期、读取马上开始时也算）。已有数字的周期在后台刷新时为 `false` |
| `figures` | `"fresh"` / `"stale"` / `"none"` | 下面这些数字属于哪种情况，见「旧数判定」 |
| `figuresPeriod` | 周期或 `null` | 这些数字属于哪个周期；`figures` 为 `"none"` 时为 `null` |
| `error` | `"readFailed"` 或 `null` | 当前周期最近一次读取失败 |
| `total` | 合计或 `null` | `{ costUsd, tokens, input, output, cached }`；没有数字时为 `null` |
| `series` | 数组 | 走势，每段 `{ start, end, costUsd, tokens, input, output, cached }` |
| `rankings` | 对象 | 排行：`tool`、`model`、`terminal`、`project` 四个数组 |

### 周期

`{ id, start, end, granularity }`。`end` 最晚到 `meta.generatedAt`。

| `id` | `start` | 粒度 |
|---|---|---|
| `"today"` | 今天本地零点 | `"hour"` |
| `"24h"` | 24 小时前（从算出这份用量的时刻往前数；v1 发布前勘误，原写从 `generatedAt` 往前数） | `"hour"` |
| `"7d"` / `"30d"` / `"90d"` | 含今天往前数 N 天的本地零点 | `"day"`；90 天按 `"week"` |
| `"custom"` | 第一天的本地零点；`end` 是最后一天的次日零点，包含今天时是算出这份用量的时刻（v1 发布前勘误：用量只在读完等变化时重算，不随时间推移重算，所以 `end` 可能早于 `generatedAt`） | 单日为 `"hour"`；超过 60 天为 `"week"`；其余 `"day"` |

按周分段时，从最后一天往前每 7 天一段，不满 7 天的那段在最前面。两个不同的自定义日期范围，`id` 都是 `"custom"`，靠 `start` 和 `end` 区分。

### 旧数判定

| 情况 | `figures` | `figuresPeriod` | `error` | `total`、`series`、`rankings` |
|---|---|---|---|---|
| 当前周期读到了 | `"fresh"` | 当前周期 | `null` | 当前周期的数字，没用量时 `total` 各项为 0 |
| 当前周期刷新失败，还保有上次读到的数 | `"fresh"` | 当前周期 | `"readFailed"` | 上次读到的数字 |
| 切了周期、正在等新数据 | `"stale"` | **上一个周期** | 看新周期有没有失败过 | 上一个周期的同一份数字 |
| 新周期读取失败，没有任何数 | `"none"` | `null` | `"readFailed"` | `total` 为 `null`，走势和排行为空数组 |
| 还没读过（未链接、刚启动） | `"none"` | `null` | `null` | 同上 |

`"stale"` 时，合计、走势、排行都来自同一份旧数，请按 `figuresPeriod` 标注它们，不要当成新周期的数。换账号或换服务器后，上一个账号的数字立即作废，下一份快照里不会再出现。

### 走势

- 首尾两段可能不满一个粒度：`24h` 的第一段从 24 小时前开始，最后一段截到算出这份用量的时刻（v1 发布前勘误：用量只在读完等变化时重算，不随时间推移重算，所以 `end` 可能早于 `generatedAt`；24 小时前也从算出用量的时刻往前数）。
- 被裁剪的情况：周期里一条用量都没有时，`series` 是空数组（`total` 各项为 0）。`today` 的走势从第一条用量所在的小时开始，更早的小时不列出（不是 0）。其他周期从周期起点列起，没用量的时段是 0。

### 排行

每项 `{ id, name, costUsd, tokens, costShare, tokenShare }`，只统计 `figures` 那份数字，并按 `filters` 筛过。

| 维度 | `id` | `name` |
|---|---|---|
| `tool` | 原始来源 id，筛选时传它 | 产品名。两个来源 id 同名时仍是两行 |
| `model` | 模型显示名，筛选时传它 | 同 `id`。几个原始模型 id 映射到同一个名字时合成一行；被打码的名字也按打码后的 `id` 合成一行，`***` 代表所有整个被打码的模型名 |
| `terminal` | 电脑名，筛选时传它 | 同 `id` |
| `project` | 项目文件夹名，只用来识别，不能筛选 | 同 `id` |

- 名字为空的用量，`id` 是空字符串（和 `options` 一致，筛选时照传），`name` 是「未知」。
- 排序：费用从高到低，同额按 Token，再按 `id`。皮肤可以自己重排。
- `costShare` 是这一项费用占全部费用的比例，`tokenShare` 同理。同一维度的占比合计为 1（浮点误差内）。
- 零分母：全部费用为 0 时（比如服务器没算出任何价格），每项 `costShare` 都是 0；Token 同理。

## `activity`：活跃时长

活跃时长单独读取：用量读失败不影响它，它也不按模型筛选（按周期、工具、终端筛选）。

| 字段 | 类型 | 含义 |
|---|---|---|
| `loading` | 布尔 | 当前周期和筛选的活跃时长还没到。已有活跃时长时刷新为 `false` |
| `available` | 布尔 | 合计可用。为 `false` 时下面三项是 `null` |
| `activeSeconds` | 整数或 `null` | 周期内去重后的活跃秒数 |
| `workSeconds` | 整数或 `null` | AI 工时：同时进行的会话各自累加的秒数 |
| `parallel` | 数字或 `null` | 平均同时运行的数量；没有活跃时为 `null` |
| `since` | 时间或 `null` | 覆盖起点，见下 |
| `series` | 数组 | 每段 `{ start, end, activeSeconds, workSeconds }` |

- **`since`**：这个周期里，从这个时刻起的活跃时长都有记录。首条记录早于周期起点时，它等于周期起点；首条记录在周期中间时，它是首条记录的时间，之前的时段不知道；还没有任何记录时为 `null`。
- **走势里的空与零**：结束时刻不晚于首条记录的时段是 `null`（不知道），之后没有活动的时段是 `0`。没读到活跃时长时，每段都是 `null`。
- 沿用旧报告时，从报告覆盖终点起才开始的时段，`activeSeconds` 和 `workSeconds` 都是 `null`。
- 走势的时段取当前周期、不按模型筛选的用量时段；用量没读到或周期里没有用量时，用这个周期完整的时段。所以有模型筛选、或 `usage.figures` 为 `"stale"` 时，它可能和 `usage.series` 的时段不同，请按每段的 `start` / `end` 对齐。

## `quota`：订阅额度

按设置里的顺序列出**全部**已开启的订阅，包括新版原生面板折叠在「其余 N 个」里的订阅。没开启任何订阅时是空数组。

| 字段 | 类型 | 含义 |
|---|---|---|
| `provider` | 字符串 | 订阅 id：`codex`、`claude-code`、`kimi-code`、`zcode`、`grok`、`cursor`、`antigravity`、`opencode-go`，以后可能新增 |
| `name` | 字符串 | 显示名 |
| `plan` | 字符串或 `null` | 套餐名，例如 `"Max"` |
| `read.state` | 枚举 | 读取状态，见下表 |
| `read.reason` | 枚举或 `null` | 类型化的原因，见下表；不带地区、路径或报错原文 |
| `read.refreshing` | 布尔 | 正在刷新 |
| `read.source` | `"live"` / `"cache"` / `"desktopRecord"` / `"localLog"` 或 `null` | 数字来源：实时读取、缓存、Claude 桌面端记录、本地日志；还没读过为 `null` |
| `read.fetchedAt` | 时间或 `null` | 读取的时间 |
| `read.dataAsOf` | 时间或 `null` | 数字本身的时间（比如缓存写下的时间） |
| `alert.tone` | `"neutral"` / `"amber"` / `"red"` | 告急程度：正常、偏快、快用完。始终按真实剩余量和速度判断，和「已用 / 剩余」偏好无关 |
| `alert.comment` | 字符串或 `null` | 原生面板同款的短评，例如「超额 17%」「进度正常」「已暂停读取」。只用来显示，不要解析 |
| `tightestMeterId` | 字符串或 `null` | 剩余最少的那一项的 `id`，在 `meters` 或 `modelMeters` 里，**可能指向模型额度**。已过重置的项和按量付费不参与；没有可比的项时为 `null` |
| `meters` | 额度项数组 | 通用窗口（5h、7d、1d、mo 等）和功能额度 |
| `modelMeters` | 额度项数组 | 单个模型的额度（Fable、Opus、Sonnet 等），不和 `meters` 重复 |
| `extraUsage` | 对象或 `null` | 按量付费，见下 |

`read.state`、`read.refreshing`、`alert.tone` 互相独立，所以「读取暂停 + 正在刷新 + 保留的旧数快用完」可以同时出现。

### 额度项

`{ id, label, utilization, resetsAt, windowSeconds, expectedUtilization, breakdown }`

| 字段 | 类型 | 含义 |
|---|---|---|
| `id` | 字符串 | 同一个订阅里唯一 |
| `label` | 字符串 | 短标签，例如 `5h`、`7d`、`mo`、`Fable` |
| `utilization` | 0–100 或 `null` | 已用百分比；已过重置时间为 `null` |
| `resetsAt` | 时间或 `null` | 重置时间；不知道时为 `null` |
| `windowSeconds` | 数字或 `null` | 窗口长度（秒）；没有固定长度（比如自然月）时为 `null` |
| `expectedUtilization` | 0–100 或 `null` | 按时间流逝此刻应该用到的百分比；缺少长度或重置时间、或已过重置时为 `null` |
| `breakdown` | `{ label, utilization }` 数组 | 这一项额度的构成，例如 Cursor 自家模型和第三方模型，0–100；没有时为空数组 |

几种边界情况：

- **没有窗口**：`meters` 和 `modelMeters` 都为空，`read.reason` 说明原因（例如 `noWindow`、`notEntitled`）；读取失败时看 `read.state`。
- **已过重置**：`utilization` 和 `expectedUtilization` 为 `null`，`resetsAt` 是过去的时间，等下次读取。所有项都过了重置、又没有别的原因时，`alert.comment` 是「已重置」。
- **没有时长**：`windowSeconds` 和 `expectedUtilization` 为 `null`。
- **已用完**：某一项 `utilization` 为 `100`。厂商只说「已用完」、不给窗口时，`meters` 为空，`read.reason` 为 `limitReached`，`alert.tone` 为 `red`。

### 按量付费 `extraUsage`

`{ enabled, spend, limit, utilization }`，没有按量付费时整个为 `null`。它不在 `meters` 里，也不参与 `tightestMeterId`。

- **Claude 超额用量**：`spend` 和 `limit` 是账户货币的「元」，App 已经从最小单位换算过；币种未知，不能当美元，也不要乘 `cnyPerUsd`。`utilization` 是 `spend ÷ limit × 100`，只在开启且上限大于 0 时给出，否则为 `null`。`enabled` 表示是否开启。
- **Cursor 按量付费**：Cursor 只给百分比，放在 `utilization`；`spend` 和 `limit` 为 `null`，`enabled` 为 `true`。

### `read.state`

| 值 | 含义 |
|---|---|
| `normal` | 正常。可能有数字，也可能没有（原因看 `read.reason`） |
| `loading` | 第一次读取中，还没有数字 |
| `needsLogin` | 需要登录或填 Key |
| `loginExpired` | 登录或 Key 已失效 |
| `readFailed` | 读取失败，可能还保留着旧数字 |
| `paused` | 网络原因暂停读取，可能还保留着旧数字 |
| `organizationPolicy` | 组织策略关闭了读取 |
| `nonSubscriptionLogin` | 当前登录方式不含订阅额度（例如 Claude Code 用的是 API Key） |

### `read.reason`

| 值 | 含义 |
|---|---|
| `egressRegionUnsupported` | 网络出口在厂商不支持的地区，已暂停（不给具体地区） |
| `egressUnconfirmed` | 无法确认网络出口，已暂停 |
| `proxyNotDetected` | 没检测到代理，按用户设置暂停 |
| `proxyUnsupported` | 代理无法照着走，已暂停 |
| `proxyUnresolved` | 系统代理没响应（自动配置脚本读不出或算不出），已暂停 |
| `vendorTrafficDisabled` | 组织策略关闭了厂商的非必要流量 |
| `signInRequired` | 没找到登录或 Key |
| `signInExpired` | 登录或 Key 已失效 |
| `credentialsUnreadable` | 读不到登录信息（例如被加密） |
| `programNotFound` | 没找到需要的程序 |
| `programOutdated` | 程序版本较旧 |
| `runtimeMissing` | 缺少运行环境（Node.js） |
| `timedOut` | 读取超时 |
| `unreachable` | 连接失败 |
| `readFailed` | 其他读取失败 |
| `limitReached` | 本期额度已用完 |
| `noWindow` | 厂商当前没有生效的额度窗口 |
| `notEntitled` | 没订阅这个套餐 |
| `notSubscriptionLogin` | 当前登录方式不含订阅额度 |
| `periodEnded` | 本期已结束 |
| `noLocalRecord` | 本机没有记录 |
| `notRead` | 还没读过 |
| `notInstalled` | 没检测到安装 |
| `noData` | 读过了，但没有数据 |

`null` 表示没有要说明的原因。读到了数字、但实时读取失败时，`read.state` 仍是 `normal`，`read.reason` 给出失败原因，`read.source` 说明数字的来源。

## 隐私

皮肤运行在断网的网页视图里，拿不到账号和密钥。

- 快照里没有：账号令牌、API Key、设备码、登录邮箱、服务器地址、本机路径、配置文件内容、IP 和网络出口地区。
- 项目名和电脑名给真名，和原生面板一致。项目名是项目文件夹的名字。
- 服务器认不出的模型，名字是工具上报的原始 id；其中像本机路径、网址、邮箱或密钥的部分会被换成 `***`。打码后相同的名字在 `options`、`filters` 和排行里都合成一个值；筛选时传 `***`，等于选中所有打码后为 `***` 的模型。
- 同步失败只给 `"failed"`，不给错误文字；暂停只给类型化的原因，不给地区。
- 小存储只存在本机（`~/Library/Application Support/Vibe Usage/Skin Storage/`），不上传；旁边记的是账号和服务器的单向摘要，不是 Key 本身。
