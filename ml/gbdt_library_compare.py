"""베이스라인 GBDT(sklearn)를 CatBoost/XGBoost/LightGBM으로 바꾸면 성능이 오르는지 확인.

compression_tradeoff.py와 같은 사용자 분할(GroupShuffleSplit 0.3, seed 0), 같은 19특징,
같은 평가(MPU 처음 보는 사용자 AUROC, 정책 1분 확인율, 내 데이터 하루씩 빼기 AUROC k=50).

    python ml/gbdt_library_compare.py mpu_probes.csv righttime-data.json --out gbdt_compare.csv
"""
import argparse
import time

import numpy as np
import pandas as pd
from catboost import CatBoostClassifier
from lightgbm import LGBMClassifier
from sklearn.metrics import average_precision_score, roc_auc_score
from sklearn.model_selection import GroupShuffleSplit
from xgboost import XGBClassifier

from common import COMMON_COLUMNS, app_table, mpu_table
from compression_tradeoff import LABEL, K, Candidate, policy_rate
from personal_analysis import valid_rows
from righttime_model import best_theta, personal_weights, windows


def make_lib(kind, **kw):
    if kind == "catboost":
        return CatBoostClassifier(iterations=kw.get("trees", 1000), depth=kw.get("depth", 6),
                                  learning_rate=kw.get("lr"), random_seed=0, verbose=0, thread_count=4)
    if kind == "xgboost":
        return XGBClassifier(n_estimators=kw["trees"], max_depth=kw["depth"], learning_rate=kw["lr"],
                             subsample=0.8, colsample_bytree=0.8, tree_method="hist", random_state=0, n_jobs=4)
    if kind == "lightgbm":
        return LGBMClassifier(n_estimators=kw["trees"], num_leaves=kw["leaves"], learning_rate=kw["lr"],
                              subsample=0.8, subsample_freq=1, colsample_bytree=0.8, min_child_samples=50,
                              random_state=0, n_jobs=4, verbose=-1)
    raise ValueError(kind)


class LibCandidate:
    def __init__(self, name, kind, **kw):
        self.name, self.kind, self.kw, self.cols = name, kind, kw, COMMON_COLUMNS

    def fit(self, pop, me=None):
        X, y, w = pop[self.cols], pop[LABEL], np.ones(len(pop))
        if me is not None and len(me):
            X = pd.concat([X, me[self.cols]])
            y = pd.concat([y, me[LABEL]])
            w = np.concatenate([w, np.full(len(me), personal_weights(len(pop), len(me), K))])
        m = make_lib(self.kind, **self.kw)
        m.fit(X.astype(float), y, sample_weight=w)  # 결측은 각 라이브러리가 직접 처리
        return _Fitted(m, self.cols)


class _Fitted:
    def __init__(self, m, cols):
        self.m, self.cols = m, cols

    def predict(self, df):
        return self.m.predict_proba(df[self.cols].astype(float))[:, 1]


def personal_auroc(c, pop, me):
    p = pd.Series(np.nan, index=me.index)
    days = me.delivered_at.dt.date
    for day in days.unique():
        f = c.fit(pop, me[days != day])
        p[me.index[days == day]] = f.predict(me[days == day])
    return roc_auc_score(me[LABEL], p)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mpu_csv")
    ap.add_argument("app_json")
    ap.add_argument("--out", default="gbdt_compare.csv")
    ap.add_argument("--boot", type=int, default=1000)
    args = ap.parse_args()

    pop = mpu_table(args.mpu_csv)
    me = valid_rows(app_table(args.app_json))
    tr, te = next(GroupShuffleSplit(test_size=0.3, random_state=0).split(pop, groups=pop.group))
    train, test = pop.iloc[tr], pop.iloc[te]
    print(f"MPU train {train.group.nunique()}명 {len(train)}개 / test {test.group.nunique()}명 {len(test)}개, "
          f"내 데이터 {len(me)}개", flush=True)

    cands = [
        Candidate("sklearn GBDT 150그루 (베이스라인)", "gbdt", COMMON_COLUMNS, trees=150),
        LibCandidate("CatBoost 기본 (1000그루, 깊이6)", "catboost"),
        LibCandidate("CatBoost 150그루, 깊이3, lr0.1", "catboost", trees=150, depth=3, lr=0.1),
        LibCandidate("CatBoost 500그루, 깊이6, lr0.03", "catboost", trees=500, depth=6, lr=0.03),
        LibCandidate("XGBoost 300그루, 깊이4, lr0.05", "xgboost", trees=300, depth=4, lr=0.05),
        LibCandidate("LightGBM 300그루, 잎15, lr0.05", "lightgbm", trees=300, leaves=15, lr=0.05),
    ]

    rows, preds = [], {}
    for c in cands:
        t0 = time.time()
        f = c.fit(train)
        p_tr, p_te = f.predict(train), f.predict(test)
        preds[c.name] = p_te
        theta = best_theta(windows(train.assign(p=p_tr)), LABEL)
        row = {"model": c.name, "mpu_auroc": roc_auc_score(test[LABEL], p_te),
               "mpu_pr_auc": average_precision_score(test[LABEL], p_te),
               "policy_1min": policy_rate(test, p_te, theta),
               "personal_auroc": personal_auroc(c, pop, me), "seconds": time.time() - t0}
        rows.append(row)
        print(f"  {c.name:34s} MPU AUROC {row['mpu_auroc']:.4f}  PR-AUC {row['mpu_pr_auc']:.4f}  "
              f"정책 {row['policy_1min']:.3f}  개인 AUROC {row['personal_auroc']:.3f}  ({row['seconds']:.0f}s)",
              flush=True)

    # 베이스라인 대비 MPU AUROC 차이의 사용자 단위 bootstrap 95% 구간
    base = cands[0].name
    y = test[LABEL].to_numpy()
    users = test.group.to_numpy()
    uniq = np.unique(users)
    idx_by_user = {u: np.where(users == u)[0] for u in uniq}
    rng = np.random.default_rng(0)
    samples = [np.concatenate([idx_by_user[u] for u in rng.choice(uniq, len(uniq))]) for _ in range(args.boot)]
    print(f"\n베이스라인 대비 MPU AUROC 차이 (사용자 {len(uniq)}명 bootstrap {args.boot}회, 95% 구간)")
    for r in rows:
        if r["model"] == base:
            continue
        d = [roc_auc_score(y[s], preds[r["model"]][s]) - roc_auc_score(y[s], preds[base][s]) for s in samples]
        lo, hi = np.percentile(d, [2.5, 97.5])
        r.update(delta=r["mpu_auroc"] - rows[0]["mpu_auroc"], delta_lo=lo, delta_hi=hi)
        print(f"  {r['model']:34s} {r['delta']:+.4f}  [{lo:+.4f}, {hi:+.4f}]")

    pd.DataFrame(rows).to_csv(args.out, index=False, encoding="utf-8-sig")
    print(f"저장 → {args.out}")


if __name__ == "__main__":
    main()
