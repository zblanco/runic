-- Worker state is newest first. Each incoming group contains reversed graph
-- events followed (in journal order) by chronological lifecycle events.
namespace EventBuffer

variable {Event : Type}

abbrev Group (α : Type) := List α × List α

def collect (pending : List Event) (g : Group Event) :=
  g.2.reverse ++ (g.1 ++ pending)

def journal (groups : List (Group Event)) :=
  groups.flatMap (fun g => g.1.reverse ++ g.2)

-- No ordering or uniqueness assumption on events. Empty groups are allowed.
theorem materialize (pending : List Event) (groups : List (Group Event)) :
    (groups.foldl collect pending).reverse = pending.reverse ++ journal groups := by
  induction groups generalizing pending with
  | nil => simp [journal]
  | cons g gs ih =>
    rw [List.foldl_cons, ih]
    simp [collect, journal, List.append_assoc]

-- The size frozen at an ambiguous append selects exactly that operation's
-- events. Retaining only the reversed suffix after its acknowledgement is
-- equivalent to collecting all later groups in a fresh buffer.
theorem retry (frozen : List Event) (later : List (Group Event)) :
    let ordered := (later.foldl collect frozen.reverse).reverse
    ordered.take frozen.length = frozen ∧
      (ordered.drop frozen.length).reverse = later.foldl collect [] := by
  dsimp
  rw [materialize]
  have tail := materialize ([] : List Event) later
  simp at tail
  simp [← tail]

end EventBuffer
