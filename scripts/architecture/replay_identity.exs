# Run in a fresh test VM. Inject a failure after one successful prompt reply.
# The source file and the compiled application on disk stay untouched.
alias Preme.Playtest.{Reproducer, Runner}

store = struct(Preme.CardStore)
decks = %{p1: [], p2: []}
play = fn -> Runner.play_game(%{store: store}, decks, turn_order: [:p2, :p1], max_steps: 5) end
%{status: :finished, attempts: [_, {1, pid, action, :ok} | _]} = play.()

source = File.read!("lib/preme/playtest/attempt.ex")
head = "def run(state, pid, action, opts) do"
[_] = :binary.matches(source, head)
Code.put_compiler_option(:ignore_module_conflict, true)

inject = fn message ->
  check = "if {pid, action} == #{inspect({pid, action})}, do: raise(#{inspect(message)})"
  Code.compile_string(String.replace(source, head, head <> "\n" <> check))
end

inject.("planned failure")
%{steps: 1, status: :crashed, findings: [%{kind: :engine_crash}]} = result = play.()

dir =
  Path.join(System.tmp_dir!(), "preme-replay-" <> Base.encode16(:crypto.strong_rand_bytes(10)))

File.mkdir!(dir)

try do
  path = Reproducer.save_bundle(dir, decks, result)
  {:reproduced, {:engine_crash, 2, 1, ^pid, ^action, _}} = Reproducer.verify_bundle(path, store)
  inject.("different failure")

  {:error, {:diverged, 2, _, {:crash, _, "different failure"}}} =
    Reproducer.verify_bundle(path, store)

  Code.compile_string(source)
  {:error, {:diverged, 2, _, :ok}} = Reproducer.verify_bundle(path, store)

  IO.puts(
    "Matched the original failure and distinguished a different failure and a successful reply."
  )
after
  File.rm_rf!(dir)
end
