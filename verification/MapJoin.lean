-- In a flat map, the two components of a branch result's ancestry
-- identify the producer and the emitted input occurrence, respectively.
-- Assume stable, collision-free identifiers and trusted ancestry.
namespace MapJoin

structure Arrival where
  producer : Nat
  item : Nat
  value : Nat
  deriving DecidableEq

def select (item producer : Nat) : List Arrival → Option Arrival
  | [] => none
  | a :: rest =>
    if a.item = item ∧ a.producer = producer then some a else select item producer rest

def collect (item : Nat) (parents : List Nat) (arrivals : List Arrival) :=
  parents.map (fun producer => select item producer arrivals)

theorem matching (item producer : Nat) (xs : List Arrival) (a : Arrival)
    (found : select item producer xs = some a) :
    a.item = item ∧ a.producer = producer := by
  induction xs with
  | nil => simp [select] at found
  | cons x rest ih =>
    rw [select] at found
    split at found
    · cases Option.some.inj found
      assumption
    · exact ih found

-- An arbitrary interleaving from another item can neither supply a missing
-- contribution nor replace a present one, even when the payloads are equal.
theorem unrelated (item : Nat) (parents : List Nat) (before after : List Arrival)
    (extra : Arrival) (other : extra.item ≠ item) :
    collect item parents (before ++ extra :: after) = collect item parents (before ++ after) := by
  apply List.map_congr_left
  intro producer _
  induction before with
  | nil => simp [select, other]
  | cons a rest ih => simp [select, ih]

-- A complete selection follows declaration order regardless of arrival order.
theorem inOrder (item : Nat) (parents : List Nat) (xs picked : List Arrival)
    (complete : collect item parents xs = picked.map some) :
    picked.map Arrival.producer = parents ∧ ∀ a ∈ picked, a.item = item := by
  induction parents generalizing picked with
  | nil => simp [collect] at complete; simp [complete]
  | cons p rest ih =>
    cases picked with
    | nil => simp [collect] at complete
    | cons a tail =>
      change select item p xs :: collect item rest xs = some a :: tail.map some at complete
      obtain ⟨head, more⟩ := List.cons.inj complete
      obtain ⟨same, parent⟩ := matching item p xs a head
      obtain ⟨order, items⟩ := ih tail more
      simp [parent, order, same]
      exact items

end MapJoin
