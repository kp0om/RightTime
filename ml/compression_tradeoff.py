"""경량화 달성률과 성능 저하 비교.

베이스라인(GBDT 일반 모델)에서 시작해 모델을 단계별로 줄이며 같은 기준으로 잰다.
  - 크기: 저장해야 하는 숫자 개수와 float32 기준 바이트 (8비트 양자화는 1바이트)
  - 연산: 예측 1번에 필요한 곱셈·덧셈 또는 비교 횟수 (기기와 무관한 값)
  - 시간: 이 PC에서 sklearn/numpy로 잰 예측 1개당 시간 (참고용, iPhone 값 아님)
  - 성능 1: MPU 처음 보는 사용자 AUROC
  - 성능 2: MPU 전달 정책 가상 실험의 1분 내 확인율
  - 성능 3: 내 데이터 하루씩 빼고 평가 AUROC (개인화 k=50 적용)

    python ml/compression_tradeoff.py mpu_probes.csv righttime-data.json --out tradeoff.csv
"""
import argparse
import time

import numpy as np
import pandas as pd
from sklearn.ensemble import GradientBoostingClassifier, RandomForestClassifier
from sklearn.impute import SimpleImputer
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import roc_auc_score
from sklearn.model_selection import GroupShuffleSplit
from sklearn.neural_network import MLPClassifier
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

from common import COMMON_COLUMNS, app_table, mpu_table
from personal_analysis import valid_rows
from righttime_model import best_theta, deliver_policy, personal_weights, windows

LABEL = "label_60s"
K = 50


# ---------- 모델 크기와 연산 수 ----------

def tree_numbers(tree):
    t = tree.tree_
    leaves = int((t.children_left == -1).sum())
    internal = t.node_count - leaves
    return 2 * internal + leaves, t.max_depth  # 내부 노드: 특징 번호 + 임계값, 잎: 값


def model_cost(est, n_feat):
    """(저장 숫자 수, 예측 1번 연산 수). 전처리(결측 대체·표준화)는 특징마다 3개로 따로 더한다."""
    pre = 3 * n_feat
    if isinstance(est, GradientBoostingClassifier):
        nums = [tree_numbers(t[0]) for t in est.estimators_]
        return pre + sum(n for n, _ in nums) + 1, sum(d for _, d in nums)
    if isinstance(est, RandomForestClassifier):
        nums = [tree_numbers(t) for t in est.estimators_]
        return pre + sum(n for n, _ in nums), sum(d for _, d in nums)
    if isinstance(est, MLPClassifier):
        w = sum(c.size for c in est.coefs_) + sum(b.size for b in est.intercepts_)
        macs = sum(c.size for c in est.coefs_)
        return pre + w, macs
    if isinstance(est, LogisticRegression):
        return pre + n_feat + 1, n_feat
    raise TypeError(est)


# ---------- 후보 모델 ----------

def make(kind, **kw):
    if kind == "gbdt":
        est = GradientBoostingClassifier(n_estimators=kw["trees"], max_depth=kw.get("depth", 3),
                                         learning_rate=kw.get("lr", 0.1), subsample=0.8, random_state=0)
        return make_pipeline(SimpleImputer(strategy="median"), est)
    if kind == "rf":
        est = RandomForestClassifier(n_estimators=kw["trees"], max_depth=kw["depth"], min_samples_leaf=20,
                                     n_jobs=-1, random_state=0)
        return make_pipeline(SimpleImputer(strategy="median"), est)
    if kind == "mlp":
        est = MLPClassifier(hidden_layer_sizes=kw["hidden"], alpha=1e-3, max_iter=300, early_stopping=True,
                            random_state=0)
        return make_pipeline(SimpleImputer(strategy="median"), StandardScaler(), est)
    return make_pipeline(SimpleImputer(strategy="median"), StandardScaler(),
                         LogisticRegression(max_iter=2000, C=0.5))


class Candidate:
    def __init__(self, name, kind, cols, bits=32, **kw):
        self.name, self.kind, self.cols, self.bits, self.kw = name, kind, cols, bits, kw

    def fit(self, pop, me=None):
        X, y, w = pop[self.cols], pop[LABEL], np.ones(len(pop))
        if me is not None and len(me):
            X = pd.concat([X, me[self.cols]])
            y = pd.concat([y, me[LABEL]])
            w = np.concatenate([w, np.full(len(me), personal_weights(len(pop), len(me), K))])
        m = make(self.kind, **self.kw)
        m.fit(X, y, **{f"{m.steps[-1][0]}__sample_weight": w})
        return Fitted(m, self.cols, self.bits)


class Fitted:
    """로지스틱은 앱과 같은 방식(결측 대체 → 표준화 → 내적)을 numpy로 계산하고, 필요하면 가중치를 양자화한다."""

    def __init__(self, model, cols, bits):
        self.model, self.cols, self.bits = model, cols, bits
        self.est = model.steps[-1][1]
        if isinstance(self.est, LogisticRegression):
            imp, sc = model.steps[0][1], model.steps[1][1]
            scale = np.where(sc.scale_ == 0, 1, sc.scale_)
            self.impute = imp.statistics_
            # 표준화를 가중치에 접어 넣는다: w' = w / s, b' = b - Σ w m / s
            w = self.est.coef_[0] / scale
            b = self.est.intercept_[0] - np.sum(self.est.coef_[0] * sc.mean_ / scale)
            self.w, self.b = quantize(w, bits), quantize(np.array([b]), bits)[0]

    def predict(self, df):
        if isinstance(self.est, LogisticRegression):
            x = df[self.cols].to_numpy(dtype=float)
            x = np.where(np.isnan(x), self.impute, x)
            return 1 / (1 + np.exp(-(x @ self.w + self.b)))
        return self.model.predict_proba(df[self.cols])[:, 1]

    def cost(self):
        nums, ops = model_cost(self.est, len(self.cols))
        if isinstance(self.est, LogisticRegression):
            nums = 2 * len(self.cols) + 1  # 접어 넣은 뒤: 결측 대체값 + 가중치 + 절편
        return nums, nums * self.bits // 8, ops


def quantize(v, bits):
    if bits == 32:
        return v.astype(np.float32).astype(float)
    if bits == 16:
        return v.astype(np.float16).astype(float)
    step = np.max(np.abs(v)) / (2 ** (bits - 1) - 1)  # 대칭 per-tensor 양자화
    return np.round(v / step) * step


# ---------- 평가 ----------

def policy_rate(test, p, theta):
    groups = windows(test.assign(p=p))
    return float(np.mean([g[LABEL].to_numpy()[deliver_policy(g.p.to_numpy(), theta)] for g in groups]))


def latency_us(f, df, reps=3):
    one = df.iloc[[0]]
    best = 1e9
    for _ in range(reps):
        t = time.perf_counter()
        for _ in range(200):
            f.predict(one)
        best = min(best, (time.perf_counter() - t) / 200)
    return best * 1e6


def personal_auroc(c, pop, me):
    p = pd.Series(np.nan, index=me.index)
    days = me.delivered_at.dt.date
    for day in days.unique():
        f = c.fit(pop, me[days != day])
        p[me.index[days == day]] = f.predict(me[days == day])
    return roc_auc_score(me[LABEL], p)


def feature_ranking(train):
    """전체 특징 로지스틱의 표준화 계수 크기 순서 (train 사용자만 사용)."""
    m = make("logistic").fit(train[COMMON_COLUMNS], train[LABEL])
    coef = np.abs(m.steps[-1][1].coef_[0])
    return [COMMON_COLUMNS[i] for i in np.argsort(-coef) if coef[i] > 0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("mpu_csv")
    ap.add_argument("app_json")
    ap.add_argument("--out", default="tradeoff.csv")
    args = ap.parse_args()

    pop = mpu_table(args.mpu_csv)
    me = valid_rows(app_table(args.app_json))
    tr, te = next(GroupShuffleSplit(test_size=0.3, random_state=0).split(pop, groups=pop.group))
    train, test = pop.iloc[tr], pop.iloc[te]
    ranked = feature_ranking(train)
    print(f"MPU train {train.group.nunique()}명 {len(train)}개 / test {test.group.nunique()}명 {len(test)}개, "
          f"내 데이터 {len(me)}개")
    print("특징 중요도 순서:", ", ".join(ranked))

    all_cols = COMMON_COLUMNS
    cands = [
        Candidate("GBDT 300그루 (더 큰 모델)", "gbdt", all_cols, trees=300),
        Candidate("GBDT 150그루 (베이스라인)", "gbdt", all_cols, trees=150),
        Candidate("GBDT 50그루", "gbdt", all_cols, trees=50),
        Candidate("GBDT 10그루", "gbdt", all_cols, trees=10, lr=0.3),
        Candidate("Random Forest 100그루", "rf", all_cols, trees=100, depth=8),
        Candidate("MLP 64-64", "mlp", all_cols, hidden=(64, 64)),
        Candidate("MLP 16", "mlp", all_cols, hidden=(16,)),
        Candidate("로지스틱 19특징 (앱 탑재)", "logistic", all_cols),
        Candidate("로지스틱 10특징", "logistic", ranked[:10]),
        Candidate("로지스틱 5특징", "logistic", ranked[:5]),
        Candidate("로지스틱 3특징", "logistic", ranked[:3]),
        Candidate("로지스틱 19특징 float16", "logistic", all_cols, bits=16),
        Candidate("로지스틱 19특징 int8", "logistic", all_cols, bits=8),
        Candidate("로지스틱 5특징 int8", "logistic", ranked[:5], bits=8),
    ]

    rows = []
    for c in cands:
        t0 = time.time()
        f = c.fit(train)
        p_tr, p_te = f.predict(train), f.predict(test)
        theta = best_theta(windows(train.assign(p=p_tr)), LABEL)
        nums, size, ops = f.cost()
        row = {"model": c.name, "features": len(c.cols), "bits": c.bits, "numbers": nums, "bytes": size,
               "ops": ops, "latency_us": latency_us(f, test),
               "mpu_auroc": roc_auc_score(test[LABEL], p_te), "policy_1min": policy_rate(test, p_te, theta),
               "personal_auroc": personal_auroc(c, pop, me)}
        rows.append(row)
        print(f"  {c.name:26s} 숫자 {nums:7d}  {size:8d}B  연산 {ops:6d}  {row['latency_us']:8.1f}µs  "
              f"MPU AUROC {row['mpu_auroc']:.3f}  정책 {row['policy_1min']:.3f}  "
              f"개인 AUROC {row['personal_auroc']:.3f}  ({time.time() - t0:.0f}s)", flush=True)

    out = pd.DataFrame(rows)
    base = out[out.model.str.contains("베이스라인")].iloc[0]
    out["size_reduction_pct"] = 100 * (1 - out.bytes / base.bytes)
    out["mpu_auroc_drop"] = base.mpu_auroc - out.mpu_auroc
    out.to_csv(args.out, index=False, encoding="utf-8-sig")
    print(f"\n즉시 전달 기준 1분 내 확인율: {np.mean([g[LABEL].iloc[0] for g in windows(test)]):.3f}")
    print(f"저장 → {args.out}")


if __name__ == "__main__":
    main()
