#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""从本机 config.json 生成可公开的默认配置（去掉麦克风、个人词条等个人信息）。
用法： make_default_config.py <config.json> <输出 config.default.json>
发布到 GitHub 和打分享包时使用；本机真正的 config.json 不再公开。
"""
import copy
import json
import os
import sys
import tempfile

DEFAULT_BASE_URL = "http://localhost:11434"


def public_config(config):
    result = copy.deepcopy(config)
    speech = result.get("speech")
    if isinstance(speech, dict):
        speech["microphone"] = ""
        speech["scene_id"] = ""
    result["audio_device_index"] = "0"
    result["developer"] = {"url_triggers": False}
    models = result.get("models")
    if isinstance(models, dict):
        models["base_url"] = DEFAULT_BASE_URL
        # 安装包不带 Whisper 大模型，默认用安装包自带的 SenseVoice。
        models["speech"] = "sensevoice-small"
    dictionary = result.get("speech_dictionary")
    if isinstance(dictionary, dict):
        for scene in dictionary.get("scenes") or []:
            # “自定义”场景是使用者自己加的词，不随软件分发。
            if isinstance(scene, dict) and scene.get("id") == "custom":
                scene["entries"] = []
    return result


def main(source, target):
    with open(source, encoding="utf-8") as handle:
        config = json.load(handle)
    data = public_config(config)
    directory = os.path.dirname(os.path.abspath(target))
    fd, temporary = tempfile.mkstemp(prefix=".config-default-", suffix=".tmp", dir=directory)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2)
        handle.write("\n")
    os.replace(temporary, target)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
