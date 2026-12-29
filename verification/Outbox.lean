-- One immutable command key. The journal and workflow writes are atomic
-- individually. Losing the only in-memory dispatch permission is permanent.
namespace Outbox

inductive Phase where
  | emitted
  | admitted
  | held
  | unknown
  | recorded (value : Nat)

open Phase

-- The last parameter is the input durably consumed by the workflow.
-- Count actual invocations independently of journal state.
inductive Reachable : Phase → Nat → Option Nat → Prop where
  | emit : Reachable emitted 0 none
  | admit : Reachable emitted n ack → Reachable admitted n ack
  | claim : Reachable admitted n ack → Reachable held n ack
  | lose : Reachable held n ack → Reachable unknown n ack
  | invoke : Reachable held n ack → Reachable unknown (n + 1) ack
  | settle (value : Nat) : Reachable unknown n ack → Reachable (recorded value) n ack
  | consume : Reachable (recorded value) n none → Reachable (recorded value) n (some value)
  | retry : Reachable phase n ack → Reachable phase n ack

def Safe (phase : Phase) (n : Nat) (ack : Option Nat) : Prop :=
  n ≤ 1 ∧
  (match phase with
    | emitted | admitted | held => n = 0
    | _ => True) ∧
  (∀ v, ack = some v → phase = recorded v)

theorem invariant {phase n ack} (h : Reachable phase n ack) : Safe phase n ack := by
  induction h with
  | emit => simp [Safe]
  | retry _ ih => exact ih
  | consume _ ih => simp [Safe, ih.1]
  | admit _ ih | claim _ ih | lose _ ih | invoke _ ih | settle _ _ ih =>
    simp [Safe] at ih ⊢
    grind

theorem single_dispatch {phase n ack} (h : Reachable phase n ack) : n ≤ 1 :=
  (invariant h).1

theorem matching_receipt {phase n v} (h : Reachable phase n (some v)) :
    phase = recorded v :=
  (invariant h).2.2 v rfl

-- Non-vacuity. There is both a delivery path and a crash path in which
-- dispatch never began and a blind retry cannot grant permission.
example (v : Nat) : Reachable (recorded v) 1 (some v) :=
  .consume (.settle v (.retry (.invoke (.claim (.admit .emit)))))

example : Reachable unknown 0 none :=
  .retry (.lose (.claim (.admit .emit)))

end Outbox

-- Recovery observes a single immutable key. The host supplies authorization,
-- the current key, and evidence bound to that key and attempt. Only an
-- admitted key may compete for a new claim. An uncertain attempt cannot.
namespace Recovery

open Outbox Outbox.Phase

structure Key where
  workspace : Nat
  workflow : Nat
  generation : Nat
  effect : Nat
  deriving DecidableEq

inductive Action where
  | skip
  | claim
  | settle (value : Nat)
  | acknowledge (value : Nat)
  deriving DecidableEq

def decide (candidate current : Key) (authorized : Bool)
    (phase : Phase) (evidence : Option Nat) : Action :=
  if authorized && candidate == current then
    match phase, evidence with
    | admitted, _ => .claim
    | unknown, some value => .settle value
    | recorded value, _ => .acknowledge value
    | _, _ => .skip
  else .skip

theorem scope_required {k c a p e} (h : decide k c a p e ≠ .skip) :
    a = true ∧ k = c := by
  unfold decide at h
  split at h
  · grind
  · contradiction

theorem no_blind_retry (k c a e) : decide k c a unknown e ≠ .claim := by
  cases e <;> simp [decide] <;> split <;> simp

theorem evidence_required {k c a p e v}
    (h : decide k c a p e = .settle v) : p = unknown ∧ e = some v := by
  unfold decide at h
  split at h
  · cases p <;> cases e <;> simp_all
  · contradiction

theorem safe_settlement {k c a p e v n ack}
    (history : Reachable p n ack) (h : decide k c a p e = .settle v) :
    Reachable (recorded v) n ack ∧ n ≤ 1 := by
  have hp := (evidence_required h).1
  subst p
  exact ⟨.settle v history, single_dispatch history⟩

theorem receipt_required {k c a p e v}
    (h : decide k c a p e = .acknowledge v) : p = recorded v := by
  unfold decide at h
  split at h
  · cases p <;> cases e <;> simp_all
  · contradiction

-- Keyset pages cover the remaining interval once, regardless of later appends.
theorem page_partition {cursor head size : Nat} (more : cursor < head)
    (positive : 0 < size) :
    let stop := cursor + min size (head - cursor)
    cursor < stop ∧ stop ≤ head ∧ stop - cursor ≤ size ∧
    ∀ i : Nat, (cursor < i ∧ i ≤ head) ↔
      ((cursor < i ∧ i ≤ stop) ∨ (stop < i ∧ i ≤ head)) := by
  dsimp
  refine ⟨by omega, by omega, by omega, ?_⟩
  intro i
  omega

example (k : Key) (v : Nat) :
    decide k k true unknown (some v) = .settle v := by simp [decide]

end Recovery
