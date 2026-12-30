# SHA-256 of the CPU netlists from the `timescale line on: as generated (IN), after <variant>-fastpath-timing.patch (OUT).
FASTPATH_CPU_IN_os20  := a3faa0637815b63f8e462843bf660ac26940be6d7645a7ade82bf98fa7e84b51
FASTPATH_CPU_OUT_os20 := f6c0e82aa92637ba1c52d974f3383a4268876acc6c0462157974bdcdf443a89a
FASTPATH_CPU_IN_os25  := 437329e8b958dac6c59797961abfb5c1f3dd94e26e167156bef2fe247dec35b7
FASTPATH_CPU_OUT_os25 := 2adbac73ee8ada11029e1d3f4748b174ef83be4b841f31d99dd27c4ca65a99d8
FASTPATH_CPU_IN_os30  := cbaf14c304f4e564addd0de8c02cd965d946f78ca3f492a01d72b8c398350b4e
FASTPATH_CPU_OUT_os30 := 830be6f34876235c044015af06e122902eaca4451ded96da42c097e200f43605
# The same netlists after <variant>-latebranch-timing.patch instead: a conditional branch does not wait for a load.
LATEBRANCH_CPU_OUT_os25 := e59528229e62bf32ec26cf2e6273fd494ab47bc720115681771517ffda49650e
LATEBRANCH_CPU_OUT_os30 := 1eb321b8f3c5d7feabdca5adc879a6f98e907fe0d1968d196e22e3bd9cd807e5
# After os30-bilinear-timing.patch: the late branch and two shorter paths, an instruction that waits for older ones (fence) sees
# them from a register, and the branch prediction does not wait for the second decode stage.
BILINEAR_CPU_OUT_os30 := 9bb069bf1dae34c03a893aceb8bc0afcc5e165bb7d60a4e4f031e8e1e1f8973c
