'use strict';

import { cpu_ticks, offload_settings, performance_status } from '../../package/vtmodem/files/usr/share/vtmodem/performance.uc';

let rows = cpu_ticks('cpu  100 8 20 300 4 5 6 7 11 1\ncpu0 60 8 10 150 2 3 4 1 11 1\n' +
	'cpu1 40 0 10 150 2 2 2 6 0 0\nintr 7 8 9\nsoftirq 97 0 4 93\n');
assert(length(keys(rows)) == 3 && length(rows.cpu) == 8, 'Ignore guest fields and non-CPU rows');
assert(rows.cpu[6] == 6 && rows.cpu0[6] == 4 && rows.cpu1[6] == 2, 'softirq time preserved per CPU');
for (let raw in [null, '', 'cpu 123', 'cpuX 1 2 3 4 5 6 7 8', 'cpu 0 0 -1 0 0 0 0 0', 'cpu 1 2 3 4 5 x 7 8'])
	assert(!length(keys(cpu_ticks(raw))), 'Malformed CPU data must not be reported');
function check(defaults) {
	return offload_settings({ load: name => assert(name == 'firewall'), foreach: function(name, type_, fn) {
		assert(name == 'firewall' && type_ == 'defaults', 'Only firewall defaults');
		fn(defaults);
	} });
}
let offload = check({ flow_offloading: 'yes', flow_offloading_hw: '0', other_option: 'private' });
assert(offload.software == 'on' && offload.hardware == 'off' && length(keys(offload)) == 2, 'Read only two UCI options');
assert(check({}).software == 'default' && check({ flow_offloading_hw: 'invalid' }).hardware === null, 'Absent option versus malformed');
assert(offload_settings({ load: () => true, foreach: function() {} }) === null, 'Missing defaults does not mean disabled');
let sample = performance_status();
assert(type(sample.cpus.cpu) == 'array' && sample.monotonic_ms > 0, 'Read CPU even without modem hardware');
print('VT_MODEM_PERFORMANCE_UC_OK\n');
