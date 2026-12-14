import matplotlib; matplotlib.use("Agg")
import matplotlib.pyplot as plt
RA, RB = 1_000_000, 4_000_000
spot = RB / RA
def out(a, fee=True):
    f = a*997 if fee else a*1000
    return f*RB//(RA*1000+f)
xs = [p/10 for p in range(1, 1001)]           # trade size, % of reserveA
fee = [ (1 - out(int(RA*x/100))/(RA*x/100)/spot)*100 for x in xs]
nofee = [ (1 - out(int(RA*x/100), False)/(RA*x/100)/spot)*100 for x in xs]
c1, c2, ink, ink2, grid = "#257de0", "#f47230", "#1f1f1f", "#6b6b6b", "#e6e6e6"
plt.rcParams.update({"font.size": 11, "font.family": "DejaVu Sans"})
fig, ax = plt.subplots(figsize=(9, 5.2), dpi=150)
ax.plot(xs, fee, color=c1, lw=2, )
for x in (1, 10, 50):
    y = fee[int(x*10)-1]
    ax.plot([x], [y], "o", ms=7, color=c1, mec="white", mew=2, zorder=5)
    ax.annotate(f"{x:g}% of pool → {y:.1f}% worse price", (x, y), xytext=(12, 14 if x == 1 else -4), ha="left", va="top",
                textcoords="offset points", color=ink, fontsize=10)
ax.set_xlabel("Trade size, % of reserveIn", color=ink2)
ax.set_ylabel("Price impact vs. spot price, %", color=ink2)
ax.set_title("Bigger trades move the price more  (pool: 1,000,000 A / 4,000,000 B)", color=ink, loc="left", fontsize=12)
ax.set_xlim(0, 100); ax.set_ylim(0, 52)
ax.grid(color=grid, lw=0.8); ax.set_axisbelow(True)
for s in ("top","right"): ax.spines[s].set_visible(False)
for s in ("left","bottom"): ax.spines[s].set_color("#bdbdbd")
ax.tick_params(colors=ink2)
fig.tight_layout(); fig.savefig("docs/price-impact.png")
for x in (0.1, 1, 5, 10, 25, 50, 100):
    a=int(RA*x/100); o=out(a); print(x, a, o, round(o/a,4), round((1-o/a/spot)*100,2))
