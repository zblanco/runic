-- Ordered results of reading every occurrence independently. Nat stands for
-- opaque occurrence metadata, a full digest, or an exact payload value.
namespace FactResolution

structure Row where
  occurrence : Nat
  digest : Nat
  loaded : Option Nat

abbrev Entry := Nat × Nat
abbrev Index := Fin 256 → Option Entry
abbrev Output := Option (List (Nat × Nat))

-- Both functions are arbitrary. No assumption of collision-free hashing.
variable (verify : Entry → Bool) (slot : Nat → Fin 256) (eligible : Nat → Bool)

def Valid (index : Index) :=
  ∀ i e, index i = some e → verify e = true

def accepted (index : Index) (e : Entry) : Bool :=
  if index (slot e.1) = some e then true else verify e

def remember (index : Index) (e : Entry) : Index :=
  fun i => if eligible e.2 && i == slot e.1 then some e else index i

theorem same_decision (index : Index) (ok : Valid verify index) (e : Entry) :
    accepted verify slot index e = verify e := by
  unfold accepted
  split
  · next hit => exact (ok _ _ hit).symm
  · rfl

theorem preserved (index : Index) (ok : Valid verify index) (e : Entry)
    (verified : verify e = true) :
    Valid verify (remember slot eligible index e) := by
  intro i candidate found
  unfold remember at found
  split at found
  · cases found
    exact verified
  · exact ok i candidate found

def direct : List Row → Output
  | [] => some []
  | r :: rs => do
    let v ← r.loaded
    if verify (r.digest, v) then
      return (r.occurrence, v) :: (← direct rs)
    else none

def reuse (index : Index) : List Row → Output
  | [] => some []
  | r :: rs => do
    let v ← r.loaded
    if accepted verify slot index (r.digest, v) then
      let next := remember slot eligible index (r.digest, v)
      return (r.occurrence, v) :: (← reuse next rs)
    else none

theorem agree (index : Index) (ok : Valid verify index) (rows : List Row) :
    reuse verify slot eligible index rows = direct verify rows := by
  induction rows generalizing index with
  | nil => rfl
  | cons r rs ih =>
    cases h : r.loaded with
    | none => simp [reuse, direct, h]
    | some v =>
      cases valid : verify (r.digest, v) with
      | false => simp [reuse, direct, h, same_decision verify slot index ok, valid]
      | true =>
        have next := preserved verify slot eligible index ok (r.digest, v) valid
        simp [reuse, direct, h, same_decision verify slot index ok, valid, ih _ next]

theorem full_recovery (rows : List Row) :
    reuse verify slot eligible (fun _ => none) rows = direct verify rows := by
  apply agree
  simp [Valid]

end FactResolution
