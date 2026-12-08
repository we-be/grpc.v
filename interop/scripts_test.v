module main

import net
import os

fn test_readiness_rejects_dead_server_on_occupied_port() ! {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0')!
	defer { listener.close() or {} }
	addr := listener.addr()!
	helper := os.join_path(@VMODROOT, 'interop', 'script_helpers.sh')
	command := 'set -e; . ${os.quoted_path(helper)}; SRV=999999999; wait_server ${addr}'
	result := os.execute('bash -c ${os.quoted_path(command)}')
	assert result.exit_code != 0
}
