FROM ollama/ollama:0.40.20@sha256:41533952898761147bfd18506b99c9a0481121ac9a2d9c006c9c53a8e9153535

RUN useradd --create-home ollama

USER ollama 

ENTRYPOINT ["/bin/ollama"]
CMD ["serve"]