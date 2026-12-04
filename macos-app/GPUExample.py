"""Optional 10-second CUDA example; runs only when explicitly submitted by the user."""
import time
import torch

if not torch.cuda.is_available():
    raise SystemExit("CUDA is unavailable. Select a Python environment with CUDA-enabled PyTorch.")

device = torch.device("cuda:0")
print("GPU:", torch.cuda.get_device_name(device), flush=True)
print("Running matrix multiplication for 10 seconds...", flush=True)
a = torch.randn(2048, 2048, device=device)
b = torch.randn(2048, 2048, device=device)
started = reported = time.monotonic()
iterations = 0
while time.monotonic() - started < 10:
    c = torch.mm(a, b)
    torch.cuda.synchronize()
    iterations += 1
    now = time.monotonic()
    if now - reported >= 1:
        print(f"Elapsed {now-started:.1f}s, iterations {iterations}", flush=True)
        reported = now
print(f"Completed: {iterations} iterations, {time.monotonic()-started:.1f}s", flush=True)
