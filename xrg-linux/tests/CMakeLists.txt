add_executable(aitoken-plot-test
    aitoken_plot_test.c
    ../src/widgets/aitoken_plot.c
    ../src/core/dataset.c
    ../src/collectors/aitoken_collector.c
    ../src/collectors/aitoken_sources.c)
target_compile_definitions(aitoken-plot-test PRIVATE XRG_CLI_TEST)
target_link_libraries(aitoken-plot-test PRIVATE
    ${GTK3_LIBRARIES} ${JSON_GLIB_LIBRARIES} ${SQLITE3_LIBRARIES} ${CURL_LIBRARIES} m)
add_test(NAME aitoken-plot COMMAND aitoken-plot-test)

find_package(Python3 REQUIRED COMPONENTS Interpreter)
add_test(NAME aitoken-sources
    COMMAND ${Python3_EXECUTABLE} -E ${CMAKE_CURRENT_SOURCE_DIR}/aitoken_sources_test.py $<TARGET_FILE:xrg-cli-test>)
set_tests_properties(aitoken-sources PROPERTIES TIMEOUT 45)

add_executable(aitoken-storage-test
    aitoken_storage_test.c
    ../src/collectors/aitoken_sources.c
    ../src/collectors/aitoken_collector.c
    ../src/core/dataset.c)
target_link_libraries(aitoken-storage-test PRIVATE
    ${GTK3_LIBRARIES} ${JSON_GLIB_LIBRARIES} ${SQLITE3_LIBRARIES} m)
add_test(NAME aitoken-storage COMMAND aitoken-storage-test)
set_tests_properties(aitoken-storage PROPERTIES TIMEOUT 30)
