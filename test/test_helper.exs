ExUnit.start(assert_receive_timeout: 5_000)

if System.get_env("LEMIEUX_ARCANA_TEST_URL") && !System.get_env("LEMIEUX_ARCANA_EXECUTABLE"),
  do: ExUnit.configure(exclude: [:release])

alias LemieuxArcana.{TestEncoder, TestMigration, TestRepo}
Application.put_env(:arcana, :embedder, TestEncoder)

case System.get_env("LEMIEUX_ARCANA_TEST_URL") do
  nil ->
    ExUnit.configure(exclude: [:postgres])

  url ->
    unless URI.parse(url).path == "/lemieux_arcana_test",
      do: raise("Use a disposable lemieux_arcana_test database")

    {:ok, _} = TestRepo.start_link(url: url, types: Arcana.PostgrexTypes, log: false)
    Ecto.Migrator.up(TestRepo, 1, TestMigration, log: false)
    Ecto.Migrator.up(TestRepo, 2, LemieuxArcana.TestGraphMigration, log: false)
end
