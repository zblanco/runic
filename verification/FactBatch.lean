-- Abstract successful transactions. A key and a value are opaque exact IDs.
namespace FactBatch

abbrev Store := Nat → Option Nat
abbrev Row := Nat × Nat

def Covers (s : Store) (rows : List Row) : Prop :=
  ∀ r ∈ rows, s r.1 = some r.2

def Extends (s t : Store) : Prop :=
  ∀ k v, s k = some v → t k = some v

-- A conflict returns none. Only the final store of a group can commit.
def save (s : Store) : List Row → Option Store
  | [] => some s
  | (k, v) :: rest =>
    if s k = none ∨ s k = some v then
      save (fun i => if i = k then some v else s i) rest
    else none

theorem success (s t : Store) (rows : List Row) (h : save s rows = some t) :
    Extends s t ∧ Covers t rows := by
  induction rows generalizing s with
  | nil =>
    simp [save] at h
    subst t
    simp [Extends, Covers]
  | cons r rs ih =>
    obtain ⟨k, v⟩ := r
    rw [save] at h
    split at h
    · rename_i ok
      obtain ⟨ext, all⟩ := ih _ h
      constructor
      · intro i x hx
        apply ext
        by_cases eq : i = k
        · subst i
          simp [hx] at ok
          simp [ok]
        · simp [eq, hx]
      · intro row mem
        rcases List.mem_cons.mp mem with eq | tail
        · subst row
          apply ext
          simp
        · exact all row tail
    · contradiction

-- Replaying a committed prefix performs no observable mutation, even after
-- unrelated immutable writes. The suffix can itself succeed or fail.
theorem retry (s t u : Store) (pre post : List Row)
    (h : save s pre = some t) (later : Extends t u) :
    save u (pre ++ post) = save u post := by
  have covered : Covers u pre := fun r mem => later _ _ ((success s t pre h).2 r mem)
  clear h
  induction pre with
  | nil => rfl
  | cons r rs ih =>
    obtain ⟨k,v⟩ := r
    have hit : u k = some v := covered (k,v) (by simp)
    have same : (fun i => if i = k then some v else u i) = u := by
      funext i
      by_cases eq : i = k <;> simp [eq,hit]
    rw [List.cons_append, save, ite_eq_left (Or.inr hit), same]
    exact ih (fun row mem => covered row (List.mem_cons_of_mem _ mem))

-- A publication has a set of immutable writes, the references to expose,
-- and the outcome of journal checks. Separate fact saves expose no references.
structure Publication where
  rows : List Row
  refs : List Row
  complete : ∀ row ∈ refs, row ∈ rows
  accepted : Bool

abbrev DB := Store × List Row

def publish (db : DB) (op : Publication) : DB :=
  match save db.1 op.rows with
  | some values => if op.accepted then (values, db.2 ++ op.refs) else db
  | none => db

-- Even a group with valid new values cannot leak them after a journal rejection.
theorem rollback (db : DB) (op : Publication)
    (rejected : op.accepted = false ∨ save db.1 op.rows = none) :
    publish db op = db := by
  rcases rejected with h | h
  · unfold publish
    split <;> simp [h]
  · simp [publish, h]

theorem preserves (db : DB) (op : Publication) (old : Covers db.1 db.2) :
    Covers (publish db op).1 (publish db op).2 := by
  unfold publish
  split
  · next values h =>
      split
      · obtain ⟨ext, covered⟩ := success _ _ _ h
        intro row mem
        rcases List.mem_append.mp mem with before | added
        · exact ext _ _ (old row before)
        · exact covered row (op.complete row added)
      · exact old
  · exact old

-- At every completed transaction boundary, including any restart prefix.
theorem history (db : DB) (ops : List Publication) (old : Covers db.1 db.2) :
    let final := ops.foldl publish db
    Covers final.1 final.2 := by
  induction ops generalizing db with
  | nil => exact old
  | cons op ops ih => exact ih _ (preserves db op old)

end FactBatch
