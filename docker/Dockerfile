# Uses one of AI Platform base images.
# You can try using different images however only this one has been tested.
FROM tensorflow/tensorflow:2.13.0-gpu
# FROM nvidia/cuda:11.8.0-runtime-ubuntu20.04
# FROM nvidia/cuda:11.8.0-cudnn8-devel-ubuntu22.04
ENV DEBIAN_FRONTEND=noninteractive

# Installs sndfile library for reading and writing audio files.
RUN apt-get update && \
    apt-get install --no-install-recommends -y \
    libsndfile-dev \
    ffmpeg \
    libnvinfer8=8.5.3-1+cuda11.8 \
    libnvinfer-plugin8=8.5.3-1+cuda11.8 && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

RUN ln -s /usr/lib/x86_64-linux-gnu/libnvinfer.so.8 /usr/lib/x86_64-linux-gnu/libnvinfer.so.7 && \
    ln -s /usr/lib/x86_64-linux-gnu/libnvinfer_plugin.so.8 /usr/lib/x86_64-linux-gnu/libnvinfer_plugin.so.7

# Upgrades Tensorflow and Tensorflow Probability
# Newer version of Tensorflow is needed for multiple VMs training
RUN pip install --upgrade pip && \
    pip install --upgrade tensorflow tensorflow-probability && \
    pip install --upgrade "ddsp[data_preparation,gcp]" && \
    pip install --upgrade jupyter

# Installs cloudml-hypertune package needed for hyperparameter tuning
# RUN pip install cloudml-hypertune
# RUN pip install scamp
# RUN pip install scamp-extensions
# RUN pip install music21
# RUN pip install soundfile

WORKDIR /root
# Installs Magenta DDSP from Github.


# Copies running script.
# COPY task.py task.py

# ENTRYPOINT ["python", "task.py"]
ENTRYPOINT ["bash"]