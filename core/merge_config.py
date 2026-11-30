#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""更新时合并配置：以新版默认配置为底（带上新增的工具/预设），但保留用户自己的设置。
用法： merge_config.py <用户当前config> <新版config(会被写成合并结果)>
合并后的结果写回第二个参数，随后由 selfupdate.sh 覆盖到安装目录。
"""
import json
import sys

# 工具里这几项由新版本决定（名称、说明、图标、类型），其余字段都保留用户改过的值。
TOOL_FIELDS_FROM_NEW = ("name", "desc", "icon", "kind")


def merge(old, new):
    # 1) 整体保留用户的这些选择（模型、语言、录音设备、更新源、开发开关、词典）
    for key in ("update_repo", "models", "speech_language", "speech_dictionary", "speech", "audio_device_index", "developer"):
        if key in old:
            new[key] = old[key]

    if isinstance(old.get("live_translate"), dict):
        live = new.setdefault("live_translate", {})
        if isinstance(live, dict):
            live.update(old["live_translate"])
        else:
            new["live_translate"] = old["live_translate"]

    # 2) 工具：新版有的工具保留用户改过的所有设置；用户自己加的工具也保留
    old_tools = old.get("tools") if isinstance(old.get("tools"), dict) else {}
    new_tools = new.setdefault("tools", {}) if old_tools or "tools" in new else {}
    for tool_id, tool in old_tools.items():
        if not isinstance(tool, dict):
            continue
        if isinstance(new_tools.get(tool_id), dict):
            for field, value in tool.items():
                if field not in TOOL_FIELDS_FROM_NEW:
                    new_tools[tool_id][field] = value
        else:
            new_tools[tool_id] = tool

    # 3) 用户自己加的预设保留
    old_presets = old.get("presets") if isinstance(old.get("presets"), dict) else {}
    if old_presets:
        new_presets = new.setdefault("presets", {})
        for preset_id, preset in old_presets.items():
            new_presets.setdefault(preset_id, preset)

    # 4) 其余用户有、新版没有的顶层设置也保留
    for key, value in old.items():
        new.setdefault(key, value)
    return new


def add_missing(current, defaults):
    """只补用户配置里缺少的内容（新工具、新预设、工具里新增的字段、新的顶层设置），已有的值一律不动。"""
    import copy
    result = copy.deepcopy(current)
    for key, value in defaults.items():
        if key not in result:
            result[key] = copy.deepcopy(value)
        elif key in ("tools", "presets", "live_translate") and isinstance(value, dict) and isinstance(result[key], dict):
            for item, item_value in value.items():
                if item not in result[key]:
                    result[key][item] = copy.deepcopy(item_value)
                elif key == "tools" and isinstance(item_value, dict) and isinstance(result[key][item], dict):
                    for field, field_value in item_value.items():
                        result[key][item].setdefault(field, copy.deepcopy(field_value))
    return result


def fill(config_path, default_path):
    """启动时调用：没有 config.json 就用默认配置生成；有则补上新版新增的内容，结果有变化才写回。"""
    import os, shutil, tempfile
    if not os.path.exists(default_path):
        return
    if not os.path.exists(config_path):
        shutil.copyfile(default_path, config_path)
        return
    try:
        current = json.load(open(config_path, encoding="utf-8"))
    except (OSError, ValueError):
        return                                   # 格式坏了交给工具集提示，不覆盖
    if not isinstance(current, dict):
        return
    merged = add_missing(current, json.load(open(default_path, encoding="utf-8")))
    if merged == current:
        return
    fd, temporary = tempfile.mkstemp(prefix=".config-", suffix=".tmp", dir=os.path.dirname(os.path.abspath(config_path)))
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(merged, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    os.replace(temporary, config_path)


if __name__ == "__main__" and len(sys.argv) == 4 and sys.argv[1] == "--fill":
    fill(sys.argv[2], sys.argv[3])
elif __name__ == "__main__":
    old = json.load(open(sys.argv[1], encoding="utf-8"))
    new = json.load(open(sys.argv[2], encoding="utf-8"))
    json.dump(merge(old, new), open(sys.argv[2], "w", encoding="utf-8"), ensure_ascii=False, indent=2)
    print("配置已合并（保留了你的快捷键/模型/设置）")
