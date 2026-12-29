# 制作和分享 Macubernetes 主题

按 **⌘, → 主题**，在「工作区主题」里选「原生」、[潮汐](../Themes/ocean.json)、[紫藤](../Themes/iris.json)或[松林](../Themes/forest.json)。YAML 编辑器默认跟随应用，也可以在编辑器设置中单独选一个主题。

## 从现有主题开始

1. 点「自定义…」，输入名称。修改内置主题会创建副本，修改已保存的自定义主题会更新该主题。
2. 选择「工作区」「状态」「YAML」或「日志」，再选颜色项。分别调整浅色和深色，预览两种外观，点「保存并使用」。建议在 Pod 列表里检查小字号的状态文字，再打开 YAML 和日志确认可读性。
3. 点「导出…」保存为 `.macubernetes.json` 文件，或点「复制 JSON」分享文本。文件只包含格式版本、名称和配色，不包含集群连接、凭据或本机设置。

收到主题后，点「导入…」选择本地 JSON 文件，或复制主题文本并点「粘贴 JSON」。预览或改名后点「导入并使用」。如果同名主题的配色不同，请换个名称。每台 Mac 最多保存 32 个自定义主题。「恢复原生」保留已保存的主题。「移除…」删除当前自定义主题并恢复原生，已导出的文件会保留。

## 手写一个主题

复制下面的 JSON，在「设置 → 主题」点「粘贴 JSON」，也可以保存为 `海岸.macubernetes.json` 再导入。示例让工作区强调色和 YAML 键名共用一对蓝色，单独调整失败状态的颜色。省略的颜色项沿用应用默认值。

```json
{
  "version": 1,
  "name": "海岸",
  "colors": {
    "palette": {
      "ocean": { "light": "#005F8A", "dark": "#75D0FF" }
    },
    "workbench": { "accent": "{palette.ocean}" },
    "status": {
      "failed": { "light": "#B42336", "dark": "#FF929C" }
    },
    "yaml": { "key": "{palette.ocean}" }
  }
}
```

每对颜色都要写 `light` 和 `dark`，使用六位 sRGB 十六进制值 `#RRGGBB`，不带透明度。需要复用时，在 `colors.palette` 定义颜色对，其他模块用 `"{palette.名称}"` 引用整对颜色。名称以英文字母开头，只能包含英文字母、数字、`_` 和 `-`，最多 40 个字符。引用区分大小写，目标必须在同一文件中存在。`palette` 内不能再引用其他颜色。应用不会从主题中执行脚本或加载远程资源。

| `colors` 下的模块 | 可用颜色项 |
| --- | --- |
| `workbench` 工作区 | `accent` 强调色、`sidebar` 侧栏、`background` 背景 |
| `status` 资源状态 | `healthy` 健康、`starting` 启动中、`unready` 未就绪或警告、`failed` 失败、`complete` 完成、`terminating` 终止中、`unknown` 未知 |
| `yaml` 编辑器 | `background`、`foreground`、`gutter`、`lineNumber`、`currentLine`、`key`、`string`、`number`、`boolean`、`null`、`comment`、`punctuation`、`anchor`、`tag` |
| `console` 日志 | `background`、`foreground`、`muted`、`info`、`warn`、`error`、`debug`、`fatal` |

## 导入前检查

- 顶层仅允许且必须包含 `version`、`name` 和 `colors`。`version` 固定为数字 `1`。`name` 去除首尾空白后需有 1 至 48 个字符，不能包含换行、控制字符、`/` 或 `:`。
- 可在编辑器中关联 [JSON Schema](theme-v1.schema.json) 检查字段名、颜色值和引用格式。请在编辑器设置中关联，勿向主题文件添加 `$schema`。应用还会核对引用目标，并检查原始文件和格式化后的 JSON 均不超过 64 KiB。

Macubernetes v1 是独立的主题格式。界面色和语法色分开配置的做法参考了 [VS Code 颜色主题](https://code.visualstudio.com/api/extension-guides/color-theme)，颜色分组和别名参考了 [Design Tokens 格式规范](https://www.designtokens.org/tr/2025.10/format/)。这两种格式的文件都需要先转换才能导入。
