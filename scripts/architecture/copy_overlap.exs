# Live and historical adapters must agree when supplied the same facts.
alias Preme.{CardDefinition, Characteristics, GameObject, LKI}

printed = %CardDefinition{oracle_id: "Printed", name: "Printed", layout: "normal"}
model = %CardDefinition{oracle_id: "Model", name: "Model", layout: "normal"}

cases =
  for zone <- [:battlefield, {:graveyard, :a}], hidden <- [true, false], copy <- [model, nil] do
    object = %GameObject{
      object_id: 1,
      owner_id: :a,
      controller_id: :a,
      timestamp: 1,
      zone: zone,
      face_down?: hidden,
      base: printed
    }

    object = put_in(object.meta.copy_base, copy)
    saved = LKI.from_object(object, %Characteristics{})
    expected = if zone == :battlefield and not hidden and copy != nil, do: model, else: printed
    ^expected = GameObject.effective_copy_base(object)
    ^expected = LKI.effective_copy_base(saved)
  end

IO.puts("#{length(cases)} live and saved copy comparisons matched")
