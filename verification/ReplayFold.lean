-- Replay of finite journals. A is a component addition. B is every other
-- event. The component merge rule and the state transition are arbitrary.
namespace ReplayFold

inductive Event (A B : Type) where
  | add (a : A)
  | other (b : B)

open Event
variable {A B S : Type}
variable (merge : A → A → Option A) (applyOne : S → Event A B → S)

-- Original eager normalization, keeping the entire prefix in reverse order.
def push : List (Event A B) → Event A B → List (Event A B)
  | add a :: rest, add b =>
    match merge a b with
    | some c => add c :: rest
    | none => add b :: add a :: rest
  | rev, event => event :: rev

-- The new accumulator includes at most one pending addition.
def step : S × Option A → Event A B → S × Option A
  | (s, none), add b => (s, some b)
  | (s, some a), add b =>
    match merge a b with
    | some c => (s, some c)
    | none => (applyOne s (.add a), some b)
  | (s, none), other b => (applyOne s (.other b), none)
  | (s, some a), other b => (applyOne (applyOne s (.add a)) (.other b), none)

def finish : S × Option A → S
  | (s, none) => s
  | (s, some a) => applyOne s (.add a)

variable (init : S)

def view : List (Event A B) → S × Option A
  | add a :: rest => (rest.reverse.foldl applyOne init, some a)
  | rev => (rev.reverse.foldl applyOne init, none)

theorem next (rev : List (Event A B)) (e : Event A B) :
    view applyOne init (push merge rev e) = step merge applyOne (view applyOne init rev) e := by
  cases rev with
  | nil => cases e <;> simp [push, step, view]
  | cons h t =>
    cases h <;> cases e <;> simp [push, step, view, List.foldl_append]
    rename_i a b
    cases hm : merge a b <;> simp

theorem foldPrefix (rev xs : List (Event A B)) :
    view applyOne init (xs.foldl (push merge) rev) =
      xs.foldl (step merge applyOne) (view applyOne init rev) := by
  induction xs generalizing rev with
  | nil => rfl
  | cons e es ih => simp only [List.foldl_cons, ih, next]

theorem flush (rev : List (Event A B)) :
    finish applyOne (view applyOne init rev) = rev.reverse.foldl applyOne init := by
  cases rev with
  | nil => rfl
  | cons h t => cases h <;> simp [finish, view, List.foldl_append]

theorem sameResult (xs : List (Event A B)) :
    finish applyOne (xs.foldl (step merge applyOne) (init, none)) =
      (xs.foldl (push merge) []).reverse.foldl applyOne init := by
  rw [← flush, foldPrefix]
  rfl

end ReplayFold
