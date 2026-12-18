# fwe-serve with the FPGA: systemd pieces

These files run the fwe-engine OpenAI server with the FPGA when the engine is there, and
GPU-only when it is not.

| File | Install as | What it does |
|---|---|---|
| `fwe-serve-launch` | `/usr/local/bin/fwe-serve-launch` | ExecStart wrapper. It reads the engine ID (`FWE1`) and PARAMS2 K_MAX from BAR0 through `/dev/xdma0_user`. If both are good, it appends `--fpga-dev /dev/xdma0 --fpga-cpu 16 --fpga-max-k 4 --fpga-share 0.10`. If not, it starts GPU-only and logs the reason to the journal. |
| `fwe-serve.service.d/fpga.conf` | `/etc/systemd/system/fwe-serve.service.d/fpga.conf` | Drop-in that routes ExecStart through the wrapper, using the unit's own command line unchanged plus `--api-key-env LLAMA_API_KEY`. It leaves the base unit's `CPUAffinity=0-15` alone: the CPU workers run there, and the FPGA worker moves itself to CPU 16 with `sched_setaffinity` (`--fpga-cpu 16`). It also adds `SupplementaryGroups=fpga`. The ExecStart line is site-specific. |
| `fwe-serve.service.d/zz-fpga-off.conf.example` | `.../fwe-serve.service.d/zz-fpga-off.conf` (temporary) | Forces GPU-only (`FWE_FPGA=off`) for an A/B test on the same server. |
| `fwe-fpga-up` | `/usr/local/bin/fwe-fpga-up` | Unloads xdma, programs the bitstream over JTAG with Vivado in batch mode, rescans PCIe, then runs `host/scripts/xdma/load-xdma.sh`. |
| `fwe-fpga-up.service` | `/etc/systemd/system/fwe-fpga-up.service` | Oneshot unit that runs `fwe-fpga-up` at boot, ordered `Before=fwe-serve.service`. `User=`, `HOME=` and the paths are site-specific. |

```
sudo install -m 755 fwe-serve-launch fwe-fpga-up /usr/local/bin/
sudo install -D -m 644 fwe-serve.service.d/fpga.conf /etc/systemd/system/fwe-serve.service.d/fpga.conf
sudo install -m 644 fwe-fpga-up.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable fwe-fpga-up
sudo systemctl restart fwe-serve
curl -s -o /dev/null -w '%{http_code}\n' localhost:8090/v1/models   # must print 401
```

The last line checks that the API key is enforced. Anything other than `401` means the
server is running without auth: check that ExecStart still ends in `--api-key-env LLAMA_API_KEY`
and that the unit's environment file sets that variable.

## Why a reboot needs all of this

The FPGA loses its configuration on a power cycle and is programmed over JTAG, so after a
boot:

1. no Xilinx function is on PCIe until the bitstream is loaded;
2. once it is loaded, a PCIe rescan is needed so the card enumerates;
3. then the patched xdma driver has to be loaded in poll mode, with its completion threads
   off the compute CPUs (`load-xdma.sh`, from the xdma poll_cpus change). Its udev rule
   gives `/dev/xdma*` group `fpga`, mode 0660.

`fwe-fpga-up.service` does those three steps in order. fwe-serve does not depend on it:
the unit is ordered before fwe-serve but not required by it, and fwe-serve does not pull
it in. If programming or the driver load fails, the wrapper finds no engine and the server
starts GPU-only.

Because of the `Before=` ordering, at boot fwe-serve still waits for fwe-fpga-up to finish
(or fail), up to its `TimeoutStartSec=600`. A hung Vivado run therefore delays fwe-serve by
up to ten minutes before it starts GPU-only.

Set the unit's `Environment=` paths for the host: the Vivado `settings64.sh`, the Tcl
script that programs the device, and `load-xdma.sh`. Its `User=` must own the Vivado
install, have access to the JTAG cable and have passwordless sudo. Stop fwe-serve before
running the unit by hand, because it unloads xdma. Use `restart`, not `start`: the unit
has `RemainAfterExit=yes`, so after boot it stays active and `start` does nothing.

```
sudo systemctl stop fwe-serve
sudo systemctl restart fwe-fpga-up && sudo journalctl -u fwe-fpga-up -b
sudo systemctl start fwe-serve
```

## Checking it

```
sudo journalctl -u fwe-serve | grep fwe-serve-launch   # "FPGA on: engine FWE1 K_MAX=4 ..." or the reason it is off
sudo journalctl -u fwe-serve | grep fpga_ddr4          # "fpga_ddr4=794.8 MiB [176 matrices, cpu=Some(16), poll=Some(true)]"
```

Measured on the target host with fwe-engine 9998565 and this drop-in (workers on 0-15, FPGA
worker on 16), through the HTTP API (chat completion, temperature 0, 200 tokens,
`timings.predicted_per_second`). Each round restarted the server in that mode, sent one
warm-up request, then the measured one:

| round | FPGA on, share 0.10 | GPU-only (`FWE_FPGA=off`) |
|---|---|---|
| 1 | 5.92 | 5.57 |
| 2 | 5.63 | 5.42 |
| 3 | 5.62 | 5.45 |
| mean | 5.72 | 5.48 |

FPGA on was about 4% faster, in line with the standalone A/B in docs/xdma-poll-cpus.md
(+3.7%). The generated text was identical in all six runs (all 200 tokens were reasoning
text). An earlier run with `CPUAffinity=0-16` measured 6.1-6.5 tok/s with the FPGA on, but
that mask let CPU workers share the FPGA worker's E-core and is not used.
