## Mosh Single-File MoDB Schema (`.mosh/state.modb`):
## Unifies sessions, append-only turn events, offloaded blobs, deterministic folios,
## durable queue/steer inbox items, and MCP SHA-256 tool pins inside one ACID file.
module Store.Schema
expose state_file_path,
schema,
sessions_table,
turns_table,
turns_by_session_index,
messages_table,
messages_by_session_index,
blobs_table,
blobs_by_session_index,
folios_table,
folios_by_session_index,
inbox_table,
inbox_by_session_index,
mcp_pins_table,
blobs_fts,
code_files_table,
code_symbols_table,
code_symbols_by_file_index,
code_edges_table,
code_edges_by_from_index,
code_edges_by_to_index,
test_links_table,
memory_table,
memory_fts,
symbols_fts,
checkpoints_table,
checkpoints_by_session_index,
world_workspaces_table,
extensions_table,
rlm_queries_table,
open_state
use Modb.Fts{FtsIndex}
use Modb.Ledger{Db, LedgerError, Schema}
use Modb.Table{Index, Table}
use Types{
  CheckpointRec,
  CodeEdgeRec,
  CodeFileRec,
  CodeSymbolRec,
  ExtensionRec,
  FolioEntry,
  InboxItem,
  McpServerPin,
  OffloadedBlob,
  RlmSubQueryRec,
  SessionMessageRec,
  SessionMeta,
  TestLinkRec,
  TurnEvent,
  VerifiedMemoryRec,
  WorldWorkspaceRec
}

state_file_path = ".mosh/state.modb"

fn schema() : Schema
  Ledger.schema(1).with_require_reason(false).with_migration(
    Ledger.migration(1, "initialize mosh schema", fn(tx) Ok(tx) end)
  )
end

fn sessions_table() : Table(Text, SessionMeta)
  Table.text_key[SessionMeta]("mosh_sessions")
end

fn turns_by_session_index() : Index(Text, TurnEvent, Text)
  Table.text_index[Text, TurnEvent]("mosh_turns_by_session", fn(t) t.session_id end)
end

fn turns_table() : Table(Text, TurnEvent)
  Table.text_key[TurnEvent]("mosh_turns").with_index(turns_by_session_index())
end

fn messages_by_session_index() : Index(Text, SessionMessageRec, Text)
  Table.text_index[Text, SessionMessageRec]("mosh_messages_by_session", fn(m) m.session_id end)
end

fn messages_table() : Table(Text, SessionMessageRec)
  Table.text_key[SessionMessageRec]("mosh_messages").with_index(messages_by_session_index())
end

fn blobs_by_session_index() : Index(Text, OffloadedBlob, Text)
  Table.text_index[Text, OffloadedBlob]("mosh_blobs_by_session", fn(b) b.session_id end)
end

fn blobs_table() : Table(Text, OffloadedBlob)
  Table.text_key[OffloadedBlob]("mosh_blobs").with_index(blobs_by_session_index())
end

fn folios_by_session_index() : Index(Text, FolioEntry, Text)
  Table.text_index[Text, FolioEntry]("mosh_folios_by_session", fn(f) f.session_id end)
end

fn folios_table() : Table(Text, FolioEntry)
  Table.text_key[FolioEntry]("mosh_folios").with_index(folios_by_session_index())
end

fn inbox_by_session_index() : Index(Text, InboxItem, Text)
  Table.text_index[Text, InboxItem]("mosh_inbox_by_session", fn(i) i.session_id end)
end

fn inbox_table() : Table(Text, InboxItem)
  Table.text_key[InboxItem]("mosh_inbox").with_index(inbox_by_session_index())
end

fn mcp_pins_table() : Table(Text, McpServerPin)
  Table.text_key[McpServerPin]("mosh_mcp_pins")
end

fn blobs_fts() : FtsIndex
  Fts.index("mosh_blobs")
end

fn code_files_table() : Table(Text, CodeFileRec)
  Table.text_key[CodeFileRec]("mosh_code_files")
end

fn code_symbols_by_file_index() : Index(Text, CodeSymbolRec, Text)
  Table.text_index[Text, CodeSymbolRec]("mosh_code_symbols_by_file", fn(s) s.file_path end)
end

fn code_symbols_table() : Table(Text, CodeSymbolRec)
  Table.text_key[CodeSymbolRec]("mosh_code_symbols").with_index(code_symbols_by_file_index())
end

fn code_edges_by_from_index() : Index(Text, CodeEdgeRec, Text)
  Table.text_index[Text, CodeEdgeRec]("mosh_code_edges_by_from", fn(e) e.from_symbol end)
end

fn code_edges_by_to_index() : Index(Text, CodeEdgeRec, Text)
  Table.text_index[Text, CodeEdgeRec]("mosh_code_edges_by_to", fn(e) e.to_symbol end)
end

fn code_edges_table() : Table(Text, CodeEdgeRec)
  Table.text_key[CodeEdgeRec]("mosh_code_edges").with_index(code_edges_by_from_index()).with_index(
    code_edges_by_to_index()
  )
end

fn test_links_table() : Table(Text, TestLinkRec)
  Table.text_key[TestLinkRec]("mosh_test_links")
end

fn memory_table() : Table(Text, VerifiedMemoryRec)
  Table.text_key[VerifiedMemoryRec]("mosh_memory")
end

fn memory_fts() : FtsIndex
  Fts.index("mosh_memory")
end

fn symbols_fts() : FtsIndex
  Fts.index("mosh_symbols")
end

fn checkpoints_by_session_index() : Index(Text, CheckpointRec, Text)
  Table.text_index[Text, CheckpointRec]("mosh_checkpoints_by_session", fn(c) c.session_id end)
end

fn checkpoints_table() : Table(Text, CheckpointRec)
  Table.text_key[CheckpointRec]("mosh_checkpoints").with_index(checkpoints_by_session_index())
end

fn world_workspaces_table() : Table(Text, WorldWorkspaceRec)
  Table.text_key[WorldWorkspaceRec]("mosh_world_workspaces")
end

fn extensions_table() : Table(Text, ExtensionRec)
  Table.text_key[ExtensionRec]("mosh_extensions")
end

fn rlm_queries_table() : Table(Text, RlmSubQueryRec)
  Table.text_key[RlmSubQueryRec]("mosh_rlm_queries")
end

fn open_state(files: Files, path: Text, now: Time) : Result(Db, LedgerError)
  if path.contains?("/")
    parts = path.split("/")
    if parts.size > 1
      folder = parts.take(parts.size - 1).join("/")
      if not folder.empty?
        _res = files.make_folder(folder)
      end
    end
  end
  Ledger.open(files, path, schema(), now)
end
