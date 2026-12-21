#!/usr/bin/env python3
"""
penpot_to_merak.py — 将 .penpot 文件转换为 MerakUI JSON。

用法:
    python penpot_to_merak.py input.penpot output.json
"""
from __future__ import annotations

import json
import sys
import zipfile
from pathlib import Path
from collections import defaultdict

NIL_UUID = "00000000-0000-0000-0000-000000000000"
MAX_DEPTH = 256
MAX_WARNINGS_PRINTED = 20


class PenpotConverter:
    def __init__(self, penpot_path: str):
        self.zip_path = Path(penpot_path)
        self.zf = zipfile.ZipFile(self.zip_path, "r")
        self.manifest = self._load_manifest()
        self.files_meta = {}                    # file_id -> file metadata
        self.pages_meta = {}                    # page_id -> page metadata
        self.shapes = {}                        # shape_id -> shape dict
        self.children = defaultdict(list)       # parent_id -> [child_id]
        self.warnings = []                      # 诊断信息

    # ------------------------------------------------------------------
    # 加载
    # ------------------------------------------------------------------
    def _load_manifest(self) -> dict:
        with self.zf.open("manifest.json") as f:
            return json.load(f)

    def _load_json(self, member: str) -> dict:
        with self.zf.open(member) as f:
            return json.load(f)

    def load(self):
        """加载所有 file、page 和 shape 元数据。"""
        names = self.zf.namelist()

        for fmeta in self.manifest.get("files", []):
            file_id = fmeta["id"]
            self.files_meta[file_id] = fmeta
            prefix = f"files/{file_id}/pages/"

            for name in names:
                if not name.startswith(prefix) or not name.endswith(".json"):
                    continue
                depth = name.count("/")
                if depth == 3:
                    # files/{file-id}/pages/{page-id}.json
                    page_id = name.split("/")[-1].replace(".json", "")
                    self.pages_meta[page_id] = self._load_json(name)
                elif depth == 4:
                    # files/{file-id}/pages/{page-id}/{shape-id}.json
                    shape_id = name.split("/")[-1].replace(".json", "")
                    self.shapes[shape_id] = self._load_json(name)

        # 重建父子关系（跳过自引用）
        self_refs = 0
        for sid, shape in self.shapes.items():
            parent = shape.get("parentId")
            if not parent:
                continue
            if parent == sid:
                self_refs += 1
                self._warn(f"shape {sid[:8]} 的 parentId 指向自身，已跳过")
                continue
            self.children[parent].append(sid)

        if self_refs:
            self._warn(f"共 {self_refs} 个 shape 存在自引用")

    def _warn(self, msg: str):
        self.warnings.append(msg)
        if len(self.warnings) <= MAX_WARNINGS_PRINTED:
            print(f"警告: {msg}", file=sys.stderr)

    # ------------------------------------------------------------------
    # Penpot → 中间表示（IR）
    # ------------------------------------------------------------------
    def _ir_from_shape(self, shape: dict) -> dict:
        """把 Penpot shape 归一化成一个内部 IR，屏蔽 Penpot 字段差异。"""
        sr = shape.get("selrect", {}) or {}
        return {
            "id": shape["id"],
            "name": shape.get("name", ""),
            "type": shape.get("type", "rect"),
            "x": shape.get("x", sr.get("x", 0)),
            "y": shape.get("y", sr.get("y", 0)),
            "w": shape.get("width", sr.get("width", 0)),
            "h": shape.get("height", sr.get("height", 0)),
            "fills": shape.get("fills", []) or [],
            "strokes": shape.get("strokes", []) or [],
            "text": shape.get("text"),
            "layout": shape.get("layout"),
            "raw": shape,
        }

    # ------------------------------------------------------------------
    # IR → MerakUI 节点
    # ------------------------------------------------------------------
    def _merak_type(self, ir: dict) -> str:
        """shape 类型 → MerakUI 控件类型。"""
        t = ir["type"]
        if t == "frame":
            layout = ir.get("layout") or {}
            if isinstance(layout, dict) and layout.get("type") == "flex":
                direction = layout.get("dir", "row")
                return "HorizontalBox" if direction == "row" else "VerticalBox"
            return "CanvasPanel"
        if t == "group":
            return "StackPanel"
        if t == "text":
            return "TextBlock"
        if t == "image":
            return "Image"
        if t == "rect":
            # 装饰矩形目前映射为空 CanvasPanel；接入 Border/矩形控件后改这里
            return "CanvasPanel"
        # circle / path / bool / svg-raw 暂不映射
        return "CanvasPanel"

    def _merak_slot(self, ir: dict, parent_type: str) -> dict:
        """根据父容器类型，生成对应的 slot。"""
        if parent_type in ("CanvasPanel", "StackPanel"):
            return {
                "type": "CanvasSlot" if parent_type == "CanvasPanel" else "StackSlot",
                "position": [ir["x"], ir["y"]],
                "size": [ir["w"], ir["h"]],
                "pivot": [0, 0],
            }

        if parent_type in ("HorizontalBox", "VerticalBox"):
            raw = ir.get("raw", {}) or {}
            layout_item = raw.get("layoutItem") or {}
            slot = {
                "type": "FlexibleSlot",
                "flex_grow": layout_item.get("flexGrow", 1),
                "flex_shrink": layout_item.get("flexShrink", 0),
                "flex_basis": layout_item.get("flexBasis", 0),
                "margin": {
                    "left": layout_item.get("marginLeft", 0),
                    "top": layout_item.get("marginTop", 0),
                    "right": layout_item.get("marginRight", 0),
                    "bottom": layout_item.get("marginBottom", 0),
                },
            }
            align = layout_item.get("alignSelf")
            if align:
                slot["align_self"] = align.capitalize()
            return slot

        return {
            "type": "CanvasSlot",
            "position": [ir["x"], ir["y"]],
            "size": [ir["w"], ir["h"]],
        }

    def _convert_shape(self, shape_id: str, parent_type: str = None,
                       visited: set = None, depth: int = 0) -> dict | None:
        """递归转换一个 shape 及其子树，带循环检测和深度限制。"""
        if visited is None:
            visited = set()

        if depth > MAX_DEPTH:
            self._warn(f"递归深度超过 {MAX_DEPTH}，跳过 {shape_id[:8]}")
            return None

        if shape_id in visited:
            self._warn(f"检测到循环引用，跳过 {shape_id[:8]}")
            return None

        visited.add(shape_id)

        shape = self.shapes.get(shape_id)
        if not shape:
            self._warn(f"shape {shape_id[:8]} 不存在，跳过")
            return None

        ir = self._ir_from_shape(shape)
        merak_type = self._merak_type(ir)
        if merak_type is None:
            return None

        node = {
            "type": merak_type,
            "name": ir["name"] or shape_id[:8],
        }

        if parent_type:
            node["slot"] = self._merak_slot(ir, parent_type)

        # 类型特有属性
        if merak_type == "TextBlock":
            node.update({
                "text": ir.get("text") or "",
                "font_color": self._color_from_fills(ir["fills"]),
                "font_size": self._font_size(ir["raw"]),
                "font": self._font_family(ir["raw"]),
                "word_wrap": True,
                "horizontal_alignment": "Start",
                "vertical_alignment": "Top",
            })
        elif merak_type == "Image":
            node.update({
                "source": self._image_source(ir["raw"]),
                "fit": "Contain",
            })
        elif merak_type in ("HorizontalBox", "VerticalBox"):
            layout = ir.get("layout") or {}
            node.update({
                "spacing": layout.get("gap", 0),
                "justify": self._justify(layout),
                "align": self._align(layout),
                "children": [],
            })
        elif merak_type in ("CanvasPanel", "StackPanel"):
            node["children"] = []

        # 递归 children
        child_ids = self.children.get(shape_id, [])
        if child_ids and "children" in node:
            for cid in child_ids:
                child = self._convert_shape(cid, merak_type, visited, depth + 1)
                if child:
                    node["children"].append(child)

        return node

    # ------------------------------------------------------------------
    # 小工具
    # ------------------------------------------------------------------
    def _color_from_fills(self, fills: list) -> dict:
        for f in fills:
            if not isinstance(f, dict):
                continue
            if "color" in f:
                return self._hex_to_rgba(f["color"], f.get("opacity", 1))
            if "fillColor" in f:
                return self._hex_to_rgba(f["fillColor"], f.get("fillOpacity", 1))
        return {"r": 0, "g": 0, "b": 0, "a": 255}

    @staticmethod
    def _hex_to_rgba(hex_color: str, opacity: float = 1.0) -> dict:
        hex_color = hex_color.lstrip("#")
        if len(hex_color) == 3:
            hex_color = "".join(c * 2 for c in hex_color)
        if len(hex_color) < 6:
            return {"r": 0, "g": 0, "b": 0, "a": int(opacity * 255)}
        r = int(hex_color[0:2], 16)
        g = int(hex_color[2:4], 16)
        b = int(hex_color[4:6], 16)
        return {"r": r, "g": g, "b": b, "a": int(opacity * 255)}

    @staticmethod
    def _font_size(raw: dict) -> float:
        return raw.get("fontSize") or 16

    @staticmethod
    def _font_family(raw: dict) -> str:
        return raw.get("fontFamily") or "sans-serif"

    @staticmethod
    def _image_source(raw: dict) -> str:
        for f in raw.get("fills", []) or []:
            if isinstance(f, dict) and f.get("fillImage"):
                return f["fillImage"].get("id", "")
        return ""

    @staticmethod
    def _justify(layout: dict) -> str:
        mapping = {
            "start": "Start",
            "center": "Center",
            "end": "End",
            "space-between": "SpaceBetween",
            "space-around": "SpaceAround",
        }
        return mapping.get(layout.get("justifyContent", "start"), "Start")

    @staticmethod
    def _align(layout: dict) -> str:
        mapping = {
            "start": "Start",
            "center": "Center",
            "end": "End",
            "stretch": "Stretch",
        }
        return mapping.get(layout.get("alignItems", "start"), "Start")

    # ------------------------------------------------------------------
    # 顶层入口
    # ------------------------------------------------------------------
    def _find_root_ids(self) -> list:
        """多级兜底识别 page 根 shape。"""
        # 1. 首选：NIL_UUID 的直接子（排除 NIL_UUID 自身）
        root_ids = [rid for rid in self.children.get(NIL_UUID, []) if rid != NIL_UUID]
        if root_ids:
            return root_ids

        # 2. parentId 不在 shapes 里的（排除 parentId 是 NIL_UUID 的，它们已经在第 1 步考虑）
        root_ids = [
            sid for sid, s in self.shapes.items()
            if s.get("parentId") not in self.shapes
            and s.get("parentId") != NIL_UUID
        ]
        if root_ids:
            return root_ids

        # 3. 二次兜底：parentId 直接是 NIL_UUID
        root_ids = [
            sid for sid, s in self.shapes.items()
            if s.get("parentId") == NIL_UUID
        ]
        if root_ids:
            return root_ids

        # 4. 最后兜底：没有任何 parentId 的 shape
        root_ids = [
            sid for sid, s in self.shapes.items()
            if not s.get("parentId")
        ]
        return root_ids

    def convert(self, page_index: int = 0) -> dict:
        """选择一个 page，转成 MerakUI JSON（包含 schema + root）。"""
        pages = list(self.pages_meta.values())
        if not pages:
            raise RuntimeError("No pages found in .penpot")

        root_ids = self._find_root_ids()
        if not root_ids:
            self._warn("未找到任何根 shape，输出空树")

        visited = set()
        root_children = []
        for rid in root_ids:
            child = self._convert_shape(rid, "CanvasPanel", visited, 0)
            if child:
                root_children.append(child)

        root = {
            "type": "CanvasPanel",
            "name": "Root",
            "slot": {"type": "CanvasSlot", "layout": "StretchAll"},
            "children": root_children,
        }

        first_file = next(iter(self.files_meta.values()), {})
        window_schema = {
            "title": first_file.get("name", "Penpot Import"),
            "size": [1920, 1080],
            "minimizable": True,
            "maximizable": True,
            "resizable": True,
            "closable": True,
            "focusable": True,
            "active": True,
        }

        return {
            "version": 1,
            "schema": window_schema,
            "root": root,
        }

    def close(self):
        self.zf.close()

    def summary(self) -> str:
        """返回转换统计，便于调试。"""
        return (
            f"shapes={len(self.shapes)} "
            f"pages={len(self.pages_meta)} "
            f"files={len(self.files_meta)} "
            f"warnings={len(self.warnings)}"
        )


def main():
    if len(sys.argv) != 3:
        print("用法: python penpot_to_merak.py input.penpot output.json", file=sys.stderr)
        sys.exit(1)

    converter = PenpotConverter(sys.argv[1])
    try:
        converter.load()
        merak = converter.convert()

        with open(sys.argv[2], "w", encoding="utf-8") as f:
            json.dump(merak, f, ensure_ascii=False, indent=2)

        print(f"已转换: {sys.argv[2]}")
        print(f"统计: {converter.summary()}", file=sys.stderr)

        if converter.warnings:
            print(
                f"注意: 共 {len(converter.warnings)} 条警告，"
                f"已打印前 {min(len(converter.warnings), MAX_WARNINGS_PRINTED)} 条",
                file=sys.stderr,
            )
    finally:
        converter.close()


if __name__ == "__main__":
    main()
