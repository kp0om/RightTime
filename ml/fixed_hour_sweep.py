"""고정 시각 전달을 8~22시 매 시각으로 계산 (baseline_compare_sim.py의 [B]와 같은 방식).
하루의 시작은 8시(평가 데이터만 8~23시로 넓힘, 모델 학습은 기존 9~22시).

    python ml/fixed_hour_sweep.py mpu_probes.csv
"""
import sys

import numpy as np
import pandas as pd
from sklearn.model_selection import GroupShuffleSplit

import common
from baseline_compare_sim import LABEL, outcome, summarize, fixed_groups, best_theta_fixed
from common import COMMON_COLUMNS, mpu_table
from righttime_model import deliver_policy, fit

pop = mpu_table(sys.argv[1])
tr, te = next(GroupShuffleSplit(test_size=0.3, random_state=0).split(pop, groups=pop.group))
train, test = pop.iloc[tr], pop.iloc[te]
users = set(test.group)
common.START_HOUR, common.END_HOUR = 8, 23
wide = mpu_table(sys.argv[1])
te_w, tr_w = wide[wide.group.isin(users)], wide[~wide.group.isin(users)]
models = {"GBDT": fit("gbdt", train, LABEL), "로지스틱": fit("logistic", train, LABEL)}
p_tr = {k: m.predict_proba(tr_w[COMMON_COLUMNS])[:, 1] for k, m in models.items()}
p_te = {k: m.predict_proba(te_w[COMMON_COLUMNS])[:, 1] for k, m in models.items()}

rows, pooled = [], {k: [] for k in ["고정", *models]}
for h in range(8, 23):
    r = {"hour": h}
    for k in models:
        th = best_theta_fixed(fixed_groups(tr_w.assign(p=p_tr[k]), h))
        gte = fixed_groups(te_w.assign(p=p_te[k]), h)
        fx = [outcome(g.iloc[-1], g.delivered_at.iloc[-1]) for g in gte]
        po = [outcome(g.iloc[deliver_policy(g.p.to_numpy(), th)], g.delivered_at.iloc[-1]) for g in gte]
        if k == "GBDT":
            r["days"] = len(gte); r["고정"] = summarize(fx); pooled["고정"] += fx
        r[k] = summarize(po); pooled[k] += po
    rows.append(r)
    f, g, l = r["고정"], r["GBDT"], r["로지스틱"]
    print(f"{h:2d}시 ({r['days']:4d}일)  고정 1분 {f['c60']:.3f} 놓침 {f['missed']:.3f} 이동 {f['moving']:.3f} | "
          f"GBDT {g['c60']:.3f} {g['missed']:.3f} {g['moving']:.3f} {g['delay']:+6.0f}분 | "
          f"로지스틱 {l['c60']:.3f} {l['missed']:.3f} {l['moving']:.3f} {l['delay']:+6.0f}분", flush=True)
print("\n전체 시각 합침 (고정 시각을 8~22시 중 무작위로 고른 것과 같음, 날짜 가중):")
for k, v in pooled.items():
    s = summarize(v)
    print(f"  {k:6s} 1분 {s['c60']:.3f} 놓침 {s['missed']:.3f} 이동 {s['moving']:.3f} 지연 {s['delay']:+.0f}분")
