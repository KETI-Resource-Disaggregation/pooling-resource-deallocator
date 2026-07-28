#!/usr/bin/env python3
"""
내부 시험: GPU resource release pipeline measurement.
Outputs nanosecond timestamps T0 (inference done) and T1 (just before exit).
"""
import sys
import time
import os

def ns():
    return time.time_ns()

print(f"[T_CONTAINER_START] {ns()}", flush=True)

import torch
from transformers import GPT2LMHeadModel, GPT2Tokenizer

MODEL_ID = 'gpt2-medium'
print(f"[INFO] Loading model: {MODEL_ID}", flush=True)

tokenizer = GPT2Tokenizer.from_pretrained(MODEL_ID)
model = GPT2LMHeadModel.from_pretrained(MODEL_ID)
device = 'cuda' if torch.cuda.is_available() else 'cpu'
model = model.to(device)
model.eval()

print(f"[T_MODEL_LOADED] {ns()}", flush=True)
print(f"[INFO] Device={device}", flush=True)

inputs = tokenizer("The future of AI is", return_tensors="pt").to(device)

print(f"[T_INFER_START] {ns()}", flush=True)

with torch.no_grad():
    outputs = model.generate(
        **inputs,
        max_new_tokens=64,
        do_sample=False,
        pad_token_id=tokenizer.eos_token_id,
    )

print(f"[T0] {ns()}", flush=True)          # Inference complete
result = tokenizer.decode(outputs[0], skip_special_tokens=True)
print(f"[RESULT] {result}", flush=True)

# Minimal cleanup — then record T1 just before exit
del model, tokenizer, inputs, outputs
if torch.cuda.is_available():
    torch.cuda.synchronize()
    torch.cuda.empty_cache()

print(f"[T1] {ns()}", flush=True)          # Process about to exit
sys.exit(0)
