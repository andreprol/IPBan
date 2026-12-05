CREATE INDEX IF NOT EXISTS idx_ban_event_machine_id ON ban_event(machine_id);
CREATE INDEX IF NOT EXISTS idx_command_machine_status ON command(machine_id, status);
