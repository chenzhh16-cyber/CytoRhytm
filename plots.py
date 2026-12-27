import numpy as np
import plotly.graph_objects as go
from plotly.colors import hex_to_rgb
from plotly.subplots import make_subplots

from cytometry import GROUPS, quadrants, values

SANS = '-apple-system, BlinkMacSystemFont, "SF Pro Text", Inter, "Segoe UI", sans-serif'
MONO = 'ui-monospace, "SF Mono", Menlo, Consolas, monospace'
INK, GRAY = "#1D1D1F", "#6E6E73"
COLORS = ("#4879A6", "#C1843A", "#25867C", "#8976A2")
DENSITY = ["#FFFFFF", "#E3F1EC", "#A4D4C4", "#57AFA7", "#327987", "#263E61"]
CONFIG = dict(displaylogo=False, displayModeBar=False, scrollZoom=False)


def style(fig, height):
    fig.update_layout(
        template="plotly_white", paper_bgcolor="rgba(0,0,0,0)", plot_bgcolor="white",
        height=height, margin=dict(l=6, r=16, t=8, b=5), font=dict(family=SANS, color=INK),
        hoverlabel=dict(bgcolor="white", font_family=MONO, font_size=12),
        showlegend=False, hovermode="closest",
    )
    axes = dict(automargin=True, showgrid=True, gridcolor="#F0F0F3", zeroline=False,
                linecolor="#D3D3D9", showline=True, tickfont=dict(family=MONO, size=11, color=GRAY),
                title_font=dict(family=SANS, size=13, color=INK), title_standoff=10,
                ticks="outside", ticklen=4, tickcolor="#D3D3D9")
    fig.update_xaxes(**axes)
    fig.update_yaxes(**axes)
    return fig


def axis_range(scale):
    return [0, 5] if scale == "Log" else [0, 100000]


def canvas(data, axes, kind, cuts, render, size, bins):
    x, y, sx, sy = axes
    a, b = values(data, x, sx), values(data, y, sy)
    ranges = [axis_range(sx), axis_range(sy)]
    fig = go.Figure()
    masks = quadrants(a, b, *cuts) if kind == "cross" else {}
    heatmap = render == "密度热图"
    if heatmap:
        hist, ex, ey = np.histogram2d(a, b, bins=bins, range=ranges)
        fig.add_trace(go.Heatmap(
            x=ex, y=ey, z=hist.T, colorscale=DENSITY,
            colorbar=dict(title="事件数", thickness=8, outlinewidth=0, len=.8,
                          tickfont=dict(size=10, color=GRAY)),
            hovertemplate=f"{x}  %{{x:.2f}}<br>{y}  %{{y:.2f}}<br>事件数  %{{z}}<extra></extra>",
        ))
    # Plotly selects individual events, never heatmap bins. Keep a transparent
    # scatter layer for native box/lasso gestures in density view.
    if not heatmap or kind != "cross":
        series = masks or {"": slice(None)}
        for (name, mask), color in zip(series.items(), COLORS):
            fig.add_trace(go.Scattergl(
                x=a[mask], y=b[mask], mode="markers", name=name,
                marker=dict(color=color, size=size, opacity=0 if heatmap else .48),
                selected=dict(marker=dict(color="#095C40", opacity=.32 if heatmap else .78)),
                unselected=dict(marker=dict(opacity=0 if heatmap else .13)),
                hoverinfo="skip" if heatmap else "all",
                hovertemplate=None if heatmap else f"{x}  %{{x:.2f}}<br>{y}  %{{y:.2f}}<extra>{name}</extra>",
            ))
    if masks:
        line = dict(color="#85858D", width=1, dash="dash")
        fig.add_vline(x=cuts[0], line=line)
        fig.add_hline(y=cuts[1], line=line)
        for (name, mask), (u, v) in zip(masks.items(), [(0, 1), (1, 1), (1, 0), (0, 0)]):
            fig.add_annotation(
                x=ranges[0][u], y=ranges[1][v], xanchor="right" if u else "left",
                yanchor="top" if v else "bottom", xshift=-5 if u else 5, yshift=-5 if v else 5,
                showarrow=False, text=f"<b>{name}</b>  {mask.mean():.1%}",
                bgcolor="rgba(255,255,255,.9)", borderpad=3, font=dict(size=11, family=MONO, color=INK),
            )
    fig.update_layout(dragmode={"cross": "zoom", "box": "select", "lasso": "lasso"}[kind],
                      newselection=dict(line=dict(color="#095C40", width=1.6)))
    for update, limits in zip((fig.update_xaxes, fig.update_yaxes), ranges):
        update(range=limits, dtick=limits[1]/5, tickformat="~s")
    return style(fig, 366), masks


def comparison_plot(summary, channel):
    fig = make_subplots(rows=1, cols=2, horizontal_spacing=.19,
                        subplot_titles=["占父门 (%)", f"{channel} 中位数"])
    for col, metric in enumerate(("占父门 (%)", summary.columns[-1]), 1):
        for i, (group, color) in enumerate(zip(GROUPS, (COLORS[0], COLORS[2]))):
            rows = summary.loc[summary["组别"] == group].dropna(subset=[metric])
            if rows.empty:
                continue
            fig.add_trace(go.Box(
                x=[i]*len(rows), y=rows[metric], name=group, width=.48, boxpoints=False,
                line=dict(width=1.5, color=color), quartilemethod="linear",
                fillcolor=f"rgba{(*hex_to_rgb(color), .18)}", hoverinfo="skip",
            ), row=1, col=col)
            fig.add_trace(go.Scatter(
                x=i + (np.arange(len(rows)) - (len(rows)-1)/2) * .16,
                y=rows[metric], text=rows["样本"], mode="markers",
                marker=dict(size=9, color=color, line=dict(width=1, color="white")),
                hovertemplate="%{text}<br>%{y:,.2f}<extra></extra>",
            ), row=1, col=col)
    style(fig, 315)
    fig.update_layout(margin_t=38, dragmode=False)
    fig.update_annotations(font=dict(size=14, color=INK))
    fig.update_xaxes(showgrid=False, tickvals=[0, 1], ticktext=GROUPS, range=[-.5, 1.5])
    for col, metric in enumerate(("占父门 (%)", summary.columns[-1]), 1):
        points = summary[metric].dropna()
        if points.empty:
            fig.add_annotation(x=.5, y=.5, xref="x domain", yref="y domain",
                               text="无有效事件", showarrow=False, row=1, col=col)
            continue
        lo, hi = points.min(), points.max()
        # Leave enough headroom around the sample points, including tied values.
        pad = max((hi-lo)*.28, .5 if col == 1 else hi*.025)
        fig.update_yaxes(range=[lo-pad, hi+pad], nticks=6, col=col, row=1)
    return fig
