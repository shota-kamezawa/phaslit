FROM docker.io/genmc/genmc:v0.20.0@sha256:a01682f5a7ec385efc4415f536b0afcafc47523a987af036dae62169c04fa709

WORKDIR /work

COPY Sources/Core/CPhaslitAtomics/ /work/Sources/Core/CPhaslitAtomics/
COPY specs/genmc/ /work/specs/genmc/

ENTRYPOINT ["bash", "/work/specs/genmc/run.sh"]
