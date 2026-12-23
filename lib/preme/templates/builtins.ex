defmodule Preme.Templates.Builtins do
  @moduledoc """
  Metadata registry of template tags implemented directly in
  `Preme.Templates.Matcher` rather than in YAML template files.

  Covers parameterized keyword abilities (such as ward, protection,
  hexproof-from, bushido, soulshift, bloodthirst, toxic, and backup), modal
  spell headers, optional-cost and post-move wrappers, and activation or
  trigger timing restrictions. Consumed by `Preme.Templates.Loader` for
  template-ID validation and collision checks, and by `Preme.Templates.Matcher`
  for manifest and coverage metadata.
  """
  @builtin_template_tags %{
    "keyword:ward" => %{
      pattern: "Ward {cost} / Ward—{cost}.",
      description: "Parameterized Ward keyword ability (CR 702.21a)"
    },
    "keyword:hexproof_from" => %{
      pattern: "Hexproof from {quality}",
      description: "Parameterized Hexproof-from keyword ability (CR 702.11d)"
    },
    "keyword:protection_from_everything" => %{
      pattern: "Protection from everything",
      description: "Protection from everything keyword ability (CR 702.16j)"
    },
    "keyword:bushido" => %{
      pattern: "Bushido {n:pos_number}",
      description: "Parameterized Bushido keyword ability (CR 702.45a)"
    },
    "keyword:soulshift" => %{
      pattern: "Soulshift {n:number}",
      description: "Parameterized Soulshift keyword ability (CR 702.46a)"
    },
    "keyword:protection_from" => %{
      pattern: "Protection from {qual:protection_quality_list}",
      description: "Parameterized Protection keyword ability (CR 702.16a, 702.16g–h)"
    },
    "keyword:bloodthirst" => %{
      pattern: "Bloodthirst {n:pos_number}",
      description: "Parameterized Bloodthirst N keyword ability (CR 702.54a)"
    },
    "keyword:bloodthirst_x" => %{
      pattern: "Bloodthirst X",
      description: "Bloodthirst X keyword ability (CR 702.54b)"
    },
    "keyword:toxic" => %{
      pattern: "Toxic {n:pos_number}",
      description: "Parameterized Toxic N keyword ability (CR 702.164a)"
    },
    "keyword:backup" => %{
      pattern: "Backup {n:pos_number}",
      description: "Parameterized Backup N keyword ability (CR 702.165a)"
    },
    "modal_spell" => %{
      pattern: "Choose {count} —",
      description: "Modal spell header (CR 700.2)"
    },
    "modal_spell_repeat" => %{
      pattern: "Choose {count}. You may choose the same mode more than once.",
      description: "Repeatable-mode modal spell header (CR 700.2d)"
    },
    "may_pay_mana" => %{
      pattern: "You may pay {cost}. If you do, {body}",
      description: "Optional mana payment conditional wrapper"
    },
    "may_pay_energy" => %{
      pattern: "You may pay {amount:energy_amount}. If you do, {body}",
      description: "Optional energy payment conditional wrapper"
    },
    "may_discard" => %{
      pattern: "You may discard {cards}. If you do, {body}",
      description: "Optional discard conditional wrapper"
    },
    "may_discard_random" => %{
      pattern: "You may discard a card at random. If you do, {body}",
      description: "Optional random discard conditional wrapper"
    },
    "may_sacrifice" => %{
      pattern: "You may sacrifice {object}. If you do, {body}",
      description: "Optional sacrifice conditional wrapper"
    },
    "if_moved" => %{
      pattern: "If a {type/subtype} card was {moved} this way, {body}",
      description: "Post-move card-type/subtype conditional wrapper"
    },
    "sorcery_only" => %{
      pattern: "Activate only as a sorcery.",
      description: "Sorcery-timing activation restriction (CR 602.5b)"
    },
    "once_per_turn" => %{
      pattern: "Activate only once each turn.",
      description: "Once-per-turn activation limit (CR 602.5b)"
    },
    "max_per_turn" => %{
      pattern: "Activate no more than {N} times each turn.",
      description: "Per-turn activation count limit (CR 602.5b)"
    },
    "once" => %{
      pattern: "Activate only once.",
      description: "Once-per-object activation limit (CR 602.5b)"
    },
    "triggers_once_per_turn" => %{
      pattern: "This ability triggers only once each turn.",
      description: "Once-per-turn trigger limit (CR 603.2i)"
    },
    "activation_condition" => %{
      pattern: "Activate only if {condition}. / Activate only during {timing}.",
      description: "Conditional activation restriction (CR 602.5b)"
    }
  }

  @doc """
  Returns the map of built-in template tag IDs to `%{pattern, description}`
  metadata maps.
  """
  def builtin_template_tags, do: @builtin_template_tags
end
