FROM python:3.11-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
        gcc libxml2-dev libxslt1-dev libffi-dev libssl-dev \
        curl ca-certificates iputils-ping \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r /app/requirements.txt

# Compile the custom gNOI proto and the standard gNMI protos into /app
ARG GNMI_VERSION=v0.9.1
COPY proto/quantum_gnoi_switching.proto /app/proto/quantum_gnoi_switching.proto
RUN curl -fsSL -o /app/proto/gnmi.proto \
        "https://raw.githubusercontent.com/openconfig/gnmi/${GNMI_VERSION}/proto/gnmi/gnmi.proto" && \
    curl -fsSL -o /app/proto/gnmi_ext.proto \
        "https://raw.githubusercontent.com/openconfig/gnmi/${GNMI_VERSION}/proto/gnmi_ext/gnmi_ext.proto" && \
    sed -i 's|import "github.com/openconfig/gnmi/proto/gnmi_ext/gnmi_ext.proto";|import "gnmi_ext.proto";|' /app/proto/gnmi.proto && \
    python -m grpc_tools.protoc \
        -I/app/proto \
        --python_out=/app \
        --grpc_python_out=/app \
        /app/proto/quantum_gnoi_switching.proto /app/proto/gnmi.proto /app/proto/gnmi_ext.proto

COPY adapter.py /app/adapter.py

EXPOSE 9341 9342

CMD ["python3", "/app/adapter.py"]
