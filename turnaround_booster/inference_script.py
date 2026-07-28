#!/usr/bin/env python3
"""
GPT-2 Medium inference script for 내부 시험 baseline lifecycle measurement.
Outputs ISO8601 timestamps at each lifecycle stage to stdout.
"""
import sys
import datetime
import os

def ts():
    """UTC timestamp with millisecond precision."""
    return datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%S.%f')[:-3] + 'Z'

print(f"[T_CONTAINER_START] {ts()}", flush=True)

import torch
from transformers import GPT2LMHeadModel, GPT2Tokenizer

# Check local model cache first (pre-baked in image), then HuggingFace
LOCAL_PATH = os.environ.get('MODEL_PATH', '/model/gpt2-medium')
if os.path.isdir(LOCAL_PATH):
    MODEL_ID = LOCAL_PATH
    print(f"[INFO] Loading model from local path: {LOCAL_PATH}", flush=True)
else:
    MODEL_ID = 'gpt2-medium'
    print(f"[INFO] Loading model from HuggingFace: gpt2-medium", flush=True)

tokenizer = GPT2Tokenizer.from_pretrained(MODEL_ID)
model = GPT2LMHeadModel.from_pretrained(MODEL_ID)

device = 'cuda' if torch.cuda.is_available() else 'cpu'
model = model.to(device)
model.eval()

print(f"[T_MODEL_LOADED] {ts()}", flush=True)
print(f"[INFO] Device={device} CUDA_AVAILABLE={torch.cuda.is_available()}", flush=True)

prompt = "The future of AI is"
inputs = tokenizer(prompt, return_tensors="pt").to(device)

print(f"[T_INFER_START] {ts()}", flush=True)

with torch.no_grad():
    outputs = model.generate(
        **inputs,
        max_new_tokens=64,
        do_sample=False,
        pad_token_id=tokenizer.eos_token_id,
    )

print(f"[T_INFER_END] {ts()}", flush=True)

result = tokenizer.decode(outputs[0], skip_special_tokens=True)
print(f"[RESULT] {result}", flush=True)
print(f"[T_EXIT] {ts()}", flush=True)
sys.exit(0)
