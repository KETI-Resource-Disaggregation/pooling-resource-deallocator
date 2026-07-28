#!/usr/bin/env python3
"""
내부 시험: inference_script_v3.py
Prints [T0] (nanosecond) after inference, then immediately exits.
T1 is detected by exit_watcher sidecar via pgrep.
"""
import sys
import time
import os

os.environ.setdefault("HF_HUB_CACHE", "/model-cache")
os.environ.setdefault("TRANSFORMERS_CACHE", "/model-cache")

import torch
from transformers import GPT2LMHeadModel, GPT2Tokenizer

model = GPT2LMHeadModel.from_pretrained("gpt2-medium").to("cuda")
tokenizer = GPT2Tokenizer.from_pretrained("gpt2-medium")

inputs = tokenizer("The future of AI is", return_tensors="pt").to("cuda")
with torch.no_grad():
    outputs = model.generate(
        inputs.input_ids,
        max_new_tokens=64,
        do_sample=False,
        pad_token_id=tokenizer.eos_token_id,
    )
torch.cuda.synchronize()

# T0: inference complete (nanoseconds)
print(f"[T0] {time.time_ns()}", flush=True)

# Immediately exit — no cleanup, let exit_watcher detect T1
sys.exit(0)
