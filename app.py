from html import escape
from pathlib import Path
import re

import numpy as np
import pandas as pd
import streamlit as st

from cytometry import (
    CHANNELS, GATES, GROUPS, QUADS, SAMPLES, SAMPLE_GROUPS, TOTALS, Gate, Rule,
    compare, demo_events, gate_stats, load_gates, populations, remove_branch,
    selection_rule, store_gates,
)
from plots import COLORS, CONFIG, canvas, comparison_plot

st.set_page_config(page_title="CytoRhytm", layout="wide")
st.html(f"<style>{Path(__file__).with_name('style.css').read_text(encoding='utf-8')}</style>")
MARK = """<svg class="mark" viewBox="0 0 32 32" fill="currentColor" aria-hidden="true">
<circle cx="6" cy="10" r="2.7"/><circle cx="13.5" cy="5" r="3.3"/>
<circle cx="22.5" cy="6" r="2.4"/><circle cx="26" cy="13" r="1.6"/>
<circle cx="5.5" cy="19" r="3.4"/><circle cx="14.5" cy="15" r="4.5"/>
<circle cx="11" cy="26.5" r="2"/><circle cx="20" cy="24" r="3.6"/>
<circle cx="27" cy="21" r="1.8"/></svg>"""
MODES = ("圈门工作台", "组间统计对比")
TOOLS = {"十字象限": "cross", "矩形框选": "box", "套索选区": "lasso"}
DEFAULTS = dict(sample=SAMPLES[0], gate="Live", mode=MODES[0], x="CD4", y="CD8",
                sx="Log", sy="Log", render="散点", tool="十字象限", size=4, bins=70,
                metric="CD4", quadrant="Q3")
state = st.session_state


def reset():
    state.update(DEFAULTS)
    state.version = state.get("version", 0) + 1
    for key in list(state):
        if key.startswith("cut_"):
            del state[key]


def switch(axis, other):
    if state[axis] == state[other]:
        state[other] = state[f"last_{axis}"]
    state["s" + axis] = "Linear" if not CHANNELS[state[axis]] else "Log"


def channel_name(name):
    return f"{name} · {CHANNELS[name]}" if CHANNELS[name] else name


def pct(value):
    return "—" if pd.isna(value) else f"{value:.1f}%"


def button_text(name):
    return re.sub(r"([\\*_~\[\]<>|\x60])", r"\\\1", name)


def choose(key, value):
    state[key] = value
    state.version += 1


def commit(updated, focus):
    try:
        if load_gates() != gates:
            st.error("门树已在其他窗口更新，请重新选择后再保存。")
            return
        store_gates(updated)
    except (OSError, ValueError) as error:
        st.error(f"无法更新本地门树：{error}")
        return
    choose("gate", focus)
    st.rerun()


def csv_bytes(frame):
    result = frame.copy()
    for col in ("门", "父门"):
        if col in result:
            result[col] = result[col].map(
                lambda s: "'" + s if isinstance(s, str) and s.startswith(("=", "+", "-", "@")) else s
            )
    return result.to_csv(index=False, float_format="%.3f").encode("utf-8-sig")


def enter_mode():
    if state.mode == MODES[1]:
        state.metric = state.x


def header():
    with st.container(horizontal=True, vertical_alignment="center", key="header"):
        st.markdown(f'<div class="brand">{MARK}CytoRhytm<small>模拟数据</small></div>',
                    unsafe_allow_html=True)
        mode = st.radio("分析模式", MODES, key="mode", on_change=enter_mode, horizontal=True, label_visibility="collapsed")
        with st.container(horizontal=True, key="actions", vertical_alignment="center"):
            with st.popover("显示设置", icon=":material/tune:"):
                st.slider("散点大小", 2, 7, key="size")
                st.slider("热图每轴分箱数", 30, 130, step=10, key="bins")
                st.button("恢复默认设置", on_click=reset, width="stretch",
                          icon=":material/restart_alt:")
            download = st.empty()
    return mode, download


def navigation():
    with st.container(key="samples", border=True, gap=None):
        st.html('<div class="section-title">样本与分组<small>总事件数</small></div>')
        for group in GROUPS:
            st.html(f'<div class="group-title">{group}</div>')
            for name in SAMPLES:
                if SAMPLE_GROUPS[name] == group:
                    st.button(f"**{name}** {TOTALS[name]:,}", width="stretch", key=f"sample_{name}",
                              type="primary" if name == sample else "secondary",
                              on_click=choose, args=("sample", name))
    with st.container(key="tree", border=True, gap=None):
        st.html('<div class="section-title">门控层级<small>事件数 / 占父门</small></div>')
        for i, (name, row) in enumerate(stats.iterrows()):
            level = int(row["层级"])
            indent = "\u200b" + "\u00a0" * min(8, 2*(level-1)) + "└\u00a0" if level else ""
            label = f"**{indent}{button_text(name)}** {row['事件数']:,} *{pct(row['占父门 (%)'])}*"
            st.button(label, width="stretch", key=f"node_{i}",
                      type="primary" if name == gate else "secondary",
                      on_click=choose, args=("gate", name))
        if gate not in GATES:
            node = next(item for item in gates if item.name == gate)
            rule = node.rule
            label = {"box": "矩形", "lasso": "套索"}.get(rule.kind, rule.kind)
            st.html(f'<div class="source">{label} · {rule.x} ({rule.sx}) × {rule.y} ({rule.sy})</div>')
            if st.button("删除此门", icon=":material/delete_outline:", width="stretch", key="remove"):
                confirm_removal(node)


@st.dialog("删除子门")
def confirm_removal(node):
    kept = remove_branch(gates, node.name)
    children = len(gates) - len(kept) - 1
    suffix = f"及其 {children} 个下级门" if children else ""
    st.text(f"从所有样本删除「{node.name}」{suffix}？")
    with st.container(horizontal=True, horizontal_alignment="right"):
        if st.button("取消"):
            st.rerun()
        if st.button("确认删除", type="primary", key="delete_gate"):
            commit(kept, node.parent)


def axis(which):
    other = "y" if which == "x" else "x"
    with st.container(horizontal=True, vertical_alignment="center", key=f"axis_{which}"):
        st.html(f'<b class="axis-label">{which.upper()} 轴</b>', width="content")
        st.selectbox(f"{which.upper()} 轴通道", list(CHANNELS), key=which,
                     format_func=channel_name, on_change=switch, args=(which, other),
                     label_visibility="collapsed")
        st.radio(f"{which.upper()} 轴标度", ["Log", "Linear"], horizontal=True,
                 key="s"+which, label_visibility="collapsed")
        state[f"last_{which}"] = state[which]


def threshold(which):
    channel, scale = state[which], state["s"+which]
    key = f"cut_{which}_{channel}_{scale}"
    linear = scale == "Linear"
    base = {"FSC-A": 38000, "SSC-A": 22000}.get(channel, 10**2.5)
    if key not in state:
        state[key] = float(round(base if linear else np.log10(base), 2))
    return st.number_input(f"{which.upper()} 轴阈值", 0., 100000. if linear else 5.,
                           step=(100. if not CHANNELS[channel] else 10.) if linear else .05,
                           key=key, format="%.2f")


def save_panel(rule, count, context):
    default = rule.kind if rule.kind in QUADS else {"box": "矩形门", "lasso": "套索门"}[rule.kind]
    existing = {n.casefold() for n in stats.index}
    suggestion = default
    suffix = 1
    while suggestion.casefold() in existing:
        suffix += 1
        suggestion = f"{default}-{suffix}"
    with st.container(horizontal=True, vertical_alignment="bottom", key="save"):
        st.html(f'<div class="count"><strong>{count:,}</strong> 个事件 · 占父门 {count/len(data):.1%}</div>')
        name = st.text_input("子门名称", placeholder=suggestion, max_chars=32,
                             key=f"name_{context}", label_visibility="collapsed").strip() or suggestion
        if st.button("保存为子门", type="primary", key="save_gate", disabled=count == 0):
            if name.casefold() in existing:
                st.error("门名称已存在，请换一个名称。")
            else:
                commit([*gates, Gate(name, gate, rule)], name)


def workspace():
    with st.container(border=True, key="canvas", gap="small"):
        with st.container(horizontal=True, vertical_alignment="center", key="tools"):
            st.html(f'<div class="sample-title">{sample} · {escape(gate)}'
                    f'<small>{len(data):,} 个事件 · 占父门 {pct(stats.at[gate, "占父门 (%)"])}</small></div>')
            st.radio("渲染模式", ["散点", "密度热图"], horizontal=True,
                     label_visibility="collapsed", key="render")
            st.selectbox("圈门工具", list(TOOLS), label_visibility="collapsed", key="tool")
        kind = TOOLS[state.tool]
        axis("y")
        plot_slot = st.empty()
        axis("x")
    if data.empty:
        plot_slot.info("当前样本在此门内没有事件。可选择其他样本或返回上级门。")
        return
    axes = state.x, state.y, state.sx, state.sy
    context = "_".join((str(state.version), sample, kind, state.render, *axes))
    with st.container(border=True, key="panel", gap="small"):
        if kind == "cross":
            with st.container(horizontal=True, key="tuning", vertical_alignment="bottom"):
                quad = st.radio("保存象限", QUADS, horizontal=True, key="quadrant")
                cuts = threshold("x"), threshold("y")
        else:
            cuts = None
        fig, masks = canvas(data, axes, kind, cuts, state.render, state.size, state.bins)
        if kind == "cross":
            plot_slot.plotly_chart(fig, theme=None, config=CONFIG, key="cross_chart")
            bars = "".join(
                f'<div><b>{q}</b><span>{mask.sum():,}</span><strong>{mask.mean():.1%}</strong>'
                f'<div class="track"><div style="background:{color};width:{mask.mean():.3%}"></div></div></div>'
                for (q, mask), color in zip(masks.items(), COLORS)
            )
            st.html(f'<div class="bars">{bars}</div>')
            save_panel(Rule(*axes, quad, list(cuts)), int(masks[quad].sum()), context)
        else:
            result = plot_slot.plotly_chart(
                fig, theme=None, config=CONFIG, key=f"chart_{context}",
                on_select="rerun", selection_mode=("box", "lasso"),
            )
            rule = selection_rule(axes, kind, result.selection)
            if rule:
                save_panel(rule, int(rule.mask(data).sum()), context)
            else:
                hint = "拖动鼠标绘制矩形" if kind == "box" else "按住鼠标沿细胞群边缘绘制套索"
                st.html(f'<div class="hint">{hint}，松开后可保存为子门。</div>')
    rows = stats.reset_index().drop(columns="层级")
    if masks:
        for q, mask in masks.items():
            rows.loc[len(rows)] = [f"{gate} / {q}", gate, mask.sum(), mask.mean()*100,
                                    mask.sum()/len(groups["All"])*100]
    rows = rows.assign(样本=sample, 组别=SAMPLE_GROUPS[sample], X通道=state.x, Y通道=state.y,
                       X标度=state.sx, Y标度=state.sy)
    if cuts:
        rows = rows.assign(X阈值=cuts[0], Y阈值=cuts[1])
    return rows


def comparison():
    with st.container(border=True, key="compare", gap="small"):
        with st.container(horizontal=True, vertical_alignment="center", key="compare_head"):
            st.html(f'<div class="sample-title">{escape(gate)} · 组间统计'
                    '<small>每个点代表一个样本，通道中位数按线性强度计算</small></div>')
            metric = st.selectbox("统计通道", list(CHANNELS), format_func=channel_name,
                                  key="metric", label_visibility="collapsed")
        cohorts = {}
        for name in SAMPLES:
            parts = groups if name == sample else populations(demo_events(name), gates)
            cohorts[name] = parts, gate_stats(parts, gates)
        summary = compare(cohorts, gate, metric)
        st.plotly_chart(comparison_plot(summary, metric), theme=None, config=CONFIG, key="boxes")
        lines = []
        for group, name, _, count, parent, total, median in summary.itertuples(index=False, name=None):
            m = "—" if pd.isna(median) else f"{median:,.2f}"
            lines.append(f'<tr aria-current="{str(name == sample).lower()}"><th>{name}'
                         f'<small>{group}</small></th><td>{count:,}</td><td>{pct(parent)}</td>'
                         f'<td>{pct(total)}</td><td>{m}</td></tr>')
        st.html(f"""<div class="table-scroll"><table><thead><tr>
            <th>样本 / 组别</th><th>事件数</th><th>占父门</th><th>占全部</th>
            <th>{metric} 中位数</th></tr></thead><tbody>{''.join(lines)}</tbody></table></div>""")
        return summary


if "version" not in state:
    reset()
# Keep the inactive mode's controls across Streamlit widget cleanup.
for field in ("x", "y", "sx", "sy", "render", "tool", "metric", "quadrant"):
    state[field] = state.get(field, DEFAULTS[field])
for field in list(state):
    if field.startswith("cut_"):
        state[field] = state[field]

try:
    gates = load_gates()
except (OSError, ValueError, KeyError, TypeError) as error:
    st.error(f"无法读取本地门树，已保留原文件。{error}")
    st.stop()

sample = state.sample
groups = populations(demo_events(sample), gates)
stats = gate_stats(groups, gates)
if state.gate not in groups:
    choose("gate", "Live")
gate = state.gate
data = groups[gate]
mode, download = header()
with st.container(horizontal=True, key="desk"):
    with st.container(key="rail"):
        navigation()
    with st.container(key="work"):
        export = workspace() if mode == MODES[0] else comparison()
if export is None:
    export = stats.reset_index().assign(样本=sample, 组别=SAMPLE_GROUPS[sample])
scope = sample if mode == MODES[0] else "Control-Treated"
download.download_button("导出统计", csv_bytes(export), f"Demo-{scope}.csv", "text/csv",
                         type="primary", icon=":material/download:", on_click="ignore")
