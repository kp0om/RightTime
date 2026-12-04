"""가상 실험 비교 기준을 바꿔 다시 계산한다 (MPU 처음 보는 사용자 103명).

A. 4시간 구간 = reminder 1개. 무작위 시간 전달(시드 100개 평균) vs 즉시 vs RightTime(GBDT, 로지스틱).
B. 고정 시각 전달: 사용자-날짜마다 H시에 가장 가까운 알림(±30분 안)을 '고정 시각 알림'으로 본다.
   RightTime은 그날 9시부터 그 고정 알림까지의 알림 시점 중 p ≥ θ인 첫 시점에 전달,
   없으면 고정 알림 시점에 전달(= 마감 안전장치). θ는 train 사용자에서 같은 방식으로 고른다.
   22시를 보려고 이 실험만 test 데이터를 9~23시로 넓힌다(모델 학습은 기존 그대로 9~22시).

    python ml/baseline_compare_sim.py mpu_probes.csv
"""
import argparse

import numpy as np
import pandas as pd
from sklearn.model_selection import GroupShuffleSplit

import common
from common import COMMON_COLUMNS, mpu_table
from righttime_model import deliver_policy, fit, theta_for, windows

LABEL = "label_60s"
MOVING = ("walking", "automotive", "cycling", "running")


def outcome(r, start):
    return dict(c60=r[LABEL], missed=r.responded != 1, moving=r.act_now in MOVING,
                delay=(r.delivered_at - start).total_seconds() / 60)


def summarize(rows):
    d = pd.DataFrame(rows)
    return dict(c60=d.c60.mean(), missed=d.missed.mean(), moving=d.moving.mean(), delay=d.delay.mean())


def part_a(test, models, thetas, seeds=100):
    base = windows(test)
    out = {"즉시 전달": summarize([outcome(g.iloc[0], g.delivered_at.iloc[0]) for g in base])}
    rs = []
    for s in range(seeds):
        rng = np.random.default_rng(s)
        rs.append(summarize([outcome(g.iloc[int(rng.integers(len(g)))], g.delivered_at.iloc[0]) for g in base]))
    rs = pd.DataFrame(rs)
    out[f"무작위 시간 전달 (시드 {seeds}개 평균)"] = rs.mean().to_dict()
    out["_random_sd"] = rs.std().to_dict()
    for name, m in models.items():
        gs = windows(test.assign(p=m.predict_proba(test[COMMON_COLUMNS])[:, 1]))
        out[f"RightTime ({name})"] = summarize(
            [outcome(g.iloc[deliver_policy(g.p.to_numpy(), thetas[name])], g.delivered_at.iloc[0]) for g in gs])
    return len(base), out


def fixed_groups(df, hour, tol_min=30):
    """사용자-날짜별로 (고정 시각 알림까지의 알림들, 고정 알림 위치)."""
    df = df.sort_values("delivered_at")
    res = []
    for _, g in df.groupby([df.group, df.delivered_at.dt.date]):
        target = g.delivered_at.dt.normalize().iloc[0] + pd.Timedelta(hours=hour)
        gap = (g.delivered_at - target).abs()
        if gap.min() > pd.Timedelta(minutes=tol_min):
            continue
        j = int(np.argmin(gap.to_numpy()))
        res.append(g.iloc[: j + 1])
    return res


def best_theta_fixed(groups):
    allp = np.concatenate([g.p.to_numpy() for g in groups])
    cands = np.quantile(allp, np.linspace(0.3, 0.95, 27))
    val = lambda t: np.mean([g[LABEL].to_numpy()[deliver_policy(g.p.to_numpy(), t)] for g in groups])
    return max(cands, key=val)


def part_b(train, test_wide, models, hours):
    res = []
    for h in hours:
        row = {"hour": h}
        for name, m in models.items():
            gtr = [g for g in fixed_groups(train.assign(p=m.predict_proba(train[COMMON_COLUMNS])[:, 1]), h)]
            th = best_theta_fixed(gtr)
            gte = fixed_groups(test_wide.assign(p=m.predict_proba(test_wide[COMMON_COLUMNS])[:, 1]), h)
            fixed = summarize([outcome(g.iloc[-1], g.delivered_at.iloc[-1]) for g in gte])
            pol = summarize([outcome(g.iloc[deliver_policy(g.p.to_numpy(), th)], g.delivered_at.iloc[-1])
                             for g in gte])
            row.update(days=len(gte), fixed=fixed)
            row[name] = pol
        res.append(row)
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mpu_csv")
    args = ap.parse_args()

    pop = mpu_table(args.mpu_csv)
    tr, te = next(GroupShuffleSplit(test_size=0.3, random_state=0).split(pop, groups=pop.group))
    train, test = pop.iloc[tr], pop.iloc[te]
    test_users = set(test.group)
    common.END_HOUR = 23
    wide = mpu_table(args.mpu_csv)
    test_wide = wide[wide.group.isin(test_users)]
    train_wide = wide[~wide.group.isin(test_users)]
    print(f"train {train.group.nunique()}명 / test {test.group.nunique()}명 {len(test)}개 "
          f"(9~23시 test {len(test_wide)}개)")

    models = {"GBDT 베이스라인": fit("gbdt", train, LABEL), "앱 로지스틱 19특징": fit("logistic", train, LABEL)}
    thetas = {k: theta_for(m, train, LABEL) for k, m in models.items()}

    n, a = part_a(test, models, thetas)
    print(f"\n[A] 4시간 구간 {n}개. 1분 내 확인 / 끝내 놓침 / 이동 중 도착 / 구간 시작부터 평균 지연(분)")
    sd = a.pop("_random_sd")
    for k, v in a.items():
        print(f"  {k:28s} {v['c60']:.3f}  {v['missed']:.3f}  {v['moving']:.3f}  {v['delay']:6.1f}")
    print(f"  (무작위 시드 간 표준편차: 1분 확인 {sd['c60']:.4f}, 놓침 {sd['missed']:.4f}, 이동 {sd['moving']:.4f})")

    print("\n[B] 고정 시각 전달 vs 같은 날 RightTime (마감 = 고정 시각 알림).  지연은 고정 시각 대비(음수 = 더 일찍)")
    for r in part_b(train_wide, test_wide, models, [9, 12, 15, 18, 21, 22]):
        f = r["fixed"]
        print(f"  {r['hour']:2d}시 고정 (사용자-날짜 {r['days']}개): 1분 {f['c60']:.3f}  놓침 {f['missed']:.3f}  이동 {f['moving']:.3f}")
        for name in models:
            v = r[name]
            print(f"      RightTime {name:12s}: 1분 {v['c60']:.3f}  놓침 {v['missed']:.3f}  이동 {v['moving']:.3f}  "
                  f"평균 {v['delay']:+7.1f}분")


if __name__ == "__main__":
    main()
