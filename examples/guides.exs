defmodule GuideQuestions do
  @moduledoc false

  @manuals ~w(agent-memory.md mcp.md everyday.md extensions.md)
  # Each marker must occur in a fetched chunk. Matching the right document
  # alone would count a paragraph on an unrelated setting as a hit.
  @examples [
    {"ttl replacement", "How do I set an expiration date on a saved decision?", ~r/--ttl/i},
    {"require recall key",
     "How do I stop the agent before inference if a mandatory project memory is unavailable?",
     ~r/--require-recall-key/i},
    {"automatic continuity",
     "How can I stop automatic reminders about decisions after clearing a session?",
     ~r/\/clear/i},
    {"checkpoints", "Where are the saved copies for undo kept on disk?", ~r/\.lmx\/checkpoints/i},
    {"full output", "Which keyboard shortcut opens the unabridged results of tool calls?",
     ~r/Ctrl-O/i},
    {"startup_timeout", "How long can an MCP server take for the initial handshake?",
     ~r/startup_timeout.+60s/i},
    {"notifications cancelled", "What message is sent when a pending MCP call loses its caller?",
     ~r/notifications\/cancelled/i},
    {"credential_allowlist", "How do I let a subprocess inherit a credential variable?",
     ~r/credential_allowlist/i},
    {"required callback", "What function is mandatory when writing a Lemieux extension?",
     ~r/apply\/2.+required/i},
    {"native code", "Can I install an extension that needs a native library?",
     ~r/native code are refused/i}
  ]

  # Written separately after choosing the keyword fallback rule.
  @validation [
    {"Which flag protects a memory replacement from racing another operator?", ~r/--if-entry/i},
    {"Can I cap the number of bytes added to a request by memory recall?",
     ~r/--memory-max-bytes/i},
    {"How do I allow read-only project memory for my named agent?",
     ~r/--memory-access read-only/i},
    {"How do I redo changes that were undone in the terminal?", ~r/\/redo/i},
    {"Which key pastes an image from the clipboard?", ~r/Ctrl-V/i},
    {"How can I list saved sessions across every directory?", ~r/\/resume all/i},
    {"Which option trusts project MCP servers for just one run?", ~r/--project-mcp/i},
    {"Which field controls the silence budget of a running tool call?", ~r/tool_timeout/i},
    {"How do I stop MCP startup from opening a browser for OAuth sign-in?",
     ~r/interactive_auth/i},
    {"How can I pick an extension module when the project defines several?", ~r/--module/i},
    {"What hook can my extension use to check tool approval?", ~r/before_tool_call/i},
    {"How do I convert a harness into session options?", ~r/Harness\.session_options/i}
  ]

  @controls [
    "How tall is the Eiffel Tower?",
    "What is the unit cost of a kilowatt hour?",
    "Which pie filling is most popular?"
  ]
  @near [
    "What is the monthly price for the enterprise version of lmx?",
    "Who owns the MCP deployment in our organization?",
    "Where is the project decision database backed up in our AWS account?"
  ]

  @spec experiment() :: map()
  def experiment do
    root = Mix.Project.deps_paths()[:lemieux]

    # Use committed manuals, avoiding local workspace edits.
    sources =
      for file <- @manuals do
        {text, 0} = System.cmd("git", ["-C", root, "show", "HEAD:docs/" <> file])
        {file, text}
      end

    %{
      sources: sources,
      groups: [
        short: for({words, _, pattern} <- @examples, do: {words, pattern}),
        questions: for({_, question, pattern} <- @examples, do: {question, pattern}),
        validation: @validation
      ],
      controls: @controls,
      near: @near
    }
  end
end
