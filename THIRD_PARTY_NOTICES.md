# Third-party notices

| What | From | Licence | How it is used |
|---|---|---|---|
| Waypoint 1.5 (360p) weights | [Overworld](https://huggingface.co/Overworld/Waypoint-1.5-1B-360P) | Apache 2.0 | Downloaded by the app, never bundled. Starting point of Pretrained worlds. |
| TAEHV (HunyuanVideo 1.5) weights | [madebyollin/taehv](https://github.com/madebyollin/taehv) | MIT | Downloaded by the app. Turns pictures into the model's compact form and back. |
| mlx-swift | [ml-explore](https://github.com/ml-explore/mlx-swift) | MIT | GPU computing. |
| AgentTrainer | same author | | Recording format, Library and design system. |

Waypoint's published PyTorch code is GPL-3.0. WorldTrainer does not include or link it: the MLX model here is
written from the published architecture and checked against the released weights. Anyone distributing
WorldTrainer more widely should also check HunyuanVideo 1.5's own licence, since TAEHV decodes its latents.

Methods follow published research: Diffusion Forcing (Chen et al. 2024), Self-Forcing (Huang et al. 2025),
distribution matching distillation (Yin et al. 2024), GameNGen's decoder fine-tuning (Valevski et al. 2024),
and Dreamer 4 (Hafner et al. 2025).
