# A small firmware for the ChisLink's ESP32-C3, see README.md.
cmake_minimum_required(VERSION 3.16)
set(COMPONENTS main)
include($ENV{IDF_PATH}/tools/cmake/project.cmake)
project(pocketlink)
