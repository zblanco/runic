-- Each per-stream transition includes the state change and its reply.
-- Rejections and duplicate receipts can return the original state.
namespace GroupCommit

variable {State Reply : Type}

abbrev Request (S R : Type) := Nat × (S → S × R)

def put (db : Nat → State) (id : Nat) (value : State) :=
  fun key => if key = id then value else db key

-- FIFO individual operations read their own current head and receipts.
def serial (db : Nat → State) : List (Request State Reply) → (Nat → State) × List Reply
  | [] => (db, [])
  | (id, step) :: tail =>
    let result := step (db id)
    let rest := serial (put db id result.1) tail
    (rest.1, result.2 :: rest.2)

-- Group planning consults the same initial snapshot for each request.
def planned (snapshot db : Nat → State) :
    List (Request State Reply) → (Nat → State) × List Reply
  | [] => (db, [])
  | (id, step) :: tail =>
    let result := step (snapshot id)
    let rest := planned snapshot (put db id result.1) tail
    (rest.1, result.2 :: rest.2)

theorem independent (snapshot db : Nat → State) (requests : List (Request State Reply))
    (distinct : (requests.map Prod.fst).Nodup)
    (agree : ∀ k ∈ requests.map Prod.fst, snapshot k = db k) :
    planned snapshot db requests = serial db requests := by
  induction requests generalizing db with
  | nil => rfl
  | cons head tail ih =>
    obtain ⟨id, step⟩ := head
    simp only [List.map_cons, List.nodup_cons] at distinct
    have same := agree id (by simp)
    have later : ∀ k ∈ tail.map Prod.fst, snapshot k = put db id (step (db id)).1 k := by
      intro k hk
      have ne : k ≠ id := by
        intro eq
        exact distinct.1 (eq ▸ hk)
      rw [agree k (by simp [hk])]
      simp [put, ne]
    simp only [planned, serial, same, ih _ distinct.2 later]

theorem same_state_and_replies (db : Nat → State) (requests : List (Request State Reply))
    (distinct : (requests.map Prod.fst).Nodup) :
    planned db db requests = serial db requests :=
  independent db db requests distinct (by intros; rfl)

end GroupCommit
