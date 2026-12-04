Vibe Usage 的网页皮肤是接管菜单栏弹出面板的离线网页，请按用户的需求交付一个能直接导入 Vibe Usage 的皮肤文件夹或 ZIP。

## 最小皮肤

把以下两个 UTF-8 文件放在同一个目录。创建新作品时，请自行随机生成一个 UUID，替换清单的 id 占位文字。以后修改同一作品时保留这个 id。宽度取 320–720 pt，初始高度为正整数，`requires` 只列作品需要的能力。

`manifest.json`

```json
{
  "id": "<请为本作品随机生成 UUID>",
  "name": "用量小窗",
  "author": "示例作者",
  "version": "1.0.0",
  "interfaceVersion": 1,
  "requires": ["usage"],
  "entry": "index.html",
  "width": 360,
  "height": 220
}
```

`index.html`

```html
<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<title>用量小窗</title>
<style>
  :root { color-scheme: light dark }
  body { margin: 24px; background: Canvas; color: CanvasText; font: 16px system-ui }
  output { display: block; font-size: 40px; font-variant-numeric: tabular-nums }
</style>
<h1>用量</h1>
<p id="period">等待读数</p>
<output id="cost">—</output>
<script>
  function render({ usage }) {
    const known = usage.figures === 'fresh' || usage.figures === 'stale';
    const amount = known ? usage.total?.costUsd : null;
    document.getElementById('cost').textContent = amount == null ? '—' : '$' + amount.toFixed(2);
    document.getElementById('period').textContent = usage.figures === 'stale'
      ? '上次读数 · ' + usage.figuresPeriod.id : usage.period.id;
  }
  vibeUsage.onUpdate(render);
  if (vibeUsage.data) render(vibeUsage.data);
</script>
</html>
```

## 打包和调试

- 皮肤不能联网。字体、图片、样式、脚本和 JSON 都放在包内，用相对路径引用。解压后合计最多 5 MB（5,242,880 字节）、200 个文件。可用后缀为 html、css、js、mjs、json、svg、png、jpg、jpeg、webp、gif、woff、woff2、ttf、otf、txt、md。入口须为 HTML，使用普通文件，避免符号链接和包外路径。
- 在「设置 → 外观 → 自定义皮肤」导入，点该皮肤的「⋯ → 预览」。通过「在 Finder 中显示」编辑已安装的副本，保存后预览自动重载。内置皮肤先「复制为新皮肤」。
- 预览显示 App 已有的快照。用下方报错区定位脚本错误、被拦截的资源或导航，点「复制报错」取得错误类型及可用的文件名、行号。用下方虚构快照测试时，示例应显示 $12.50；交付的页面应从 `vibeUsage` 读数。

## 字段路径

从 `vibeUsage` 开始读，`[]` 表示数组元素。各字段的含义、单位、可空条件和动作回执见后面的 v1 接口。

| 对象路径 | 字段 |
|---|---|
{{fields}}

## 虚构快照

下面是 `vibeUsage` 去掉方法后的样子；`onUpdate` 回调和 `vibeUsage.data` 拿到的是其中的 `data`。

```json
{{snapshot}}
```

{{contract}}
